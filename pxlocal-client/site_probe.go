package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptrace"
	"net/netip"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	siteProbeTimeout = 8 * time.Second
	siteProbeWorkers = 4
	siteProbeBody    = 64 << 10
)

var errSiteProxyStopped = errors.New("请先启动代理后再进行连通检测")

const siteNonPublicDNS = "域名未解析为公网地址"

// siteLookup is the local resolver used for the pre-dial address check; tests replace it.
var siteLookup = net.DefaultResolver.LookupNetIP

var (
	siteTraceURL = "https://www.cloudflare.com/cdn-cgi/trace"
	siteExitURL  = "https://ipwho.is/"
)

type siteTarget struct {
	id, name, url string
}

var siteTargets = []siteTarget{
	{"google", "Google", "https://www.google.com/generate_204"},
	{"chatgpt", "ChatGPT", "https://chatgpt.com/"},
	{"openai", "OpenAI API", "https://api.openai.com/v1/models"},
	{"gemini", "Gemini", "https://gemini.google.com/app"},
	{"claude", "Claude", "https://claude.ai/login"},
	{"github", "GitHub", "https://github.com/"},
	{"youtube", "YouTube", "https://www.youtube.com/generate_204"},
	{"netflix", "Netflix", "https://www.netflix.com/title/81280792"},
	{"disney", "Disney+", "https://www.disneyplus.com/"},
}

type siteRoute struct {
	Mode        string   `json:"route_mode"`
	ExitNode    string   `json:"exit_node"`
	Chain       []string `json:"chain"`
	Rule        string   `json:"rule"`
	Source      string   `json:"source,omitempty"`
	Attribution string   `json:"attribution,omitempty"`
	RuleType    string   `json:"rule_type,omitempty"`
	RuleValue   string   `json:"rule_value,omitempty"`
	RuleLayer   string   `json:"rule_layer,omitempty"`
	RuleID      string   `json:"rule_id,omitempty"`
	RuleFeedID  string   `json:"rule_feed_id,omitempty"`
}

type siteProbeResult struct {
	ID         string    `json:"id"`
	Name       string    `json:"name"`
	Host       string    `json:"host"`
	URL        string    `json:"url"`
	State      string    `json:"state"`
	StatusCode int       `json:"status_code"`
	LatencyMS  int64     `json:"latency_ms"`
	Reason     string    `json:"reason"`
	CheckedAt  time.Time `json:"checked_at"`
	siteRoute
}

type siteProbeInput struct {
	Targets   []string `json:"targets"`
	CustomURL string   `json:"custom_url"`
}

type siteProbeResponse struct {
	Engine  string            `json:"engine"`
	Mode    string            `json:"mode"`
	Region  string            `json:"region,omitempty"`
	Exit    *siteExitInfo     `json:"exit,omitempty"`
	Results []siteProbeResult `json:"results"`
}

type siteExitInfo struct {
	IP     string `json:"ip,omitempty"`
	Region string `json:"region,omitempty"`
	City   string `json:"city,omitempty"`
	ISP    string `json:"isp,omitempty"`
	ASN    string `json:"asn,omitempty"`
}

type siteRouting struct {
	cfg      Config
	compiled rules
	run      proxyEngine
	active   bool
	slots    chan struct{}
	lifetime context.Context
}

func (a *app) cancelSiteRequestsLocked() {
	a.siteRevision++
	if a.siteCancel != nil {
		a.siteCancel()
		a.siteCtx, a.siteCancel = nil, nil
	}
}

func (a *app) beginSiteRouteChange() {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.siteChanging = true
	a.cancelSiteRequestsLocked()
}

func (a *app) endSiteRouteChange() {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.siteChanging = false
}

func (a *app) siteSnapshot(parent context.Context) (siteRouting, context.Context, func()) {
	a.mu.Lock()
	defer a.mu.Unlock()
	snapshot := siteRouting{cfg: a.cfg, compiled: a.rules, run: a.run}
	snapshot.active = a.run != nil && !a.switching && !a.siteChanging && !a.closing
	if a.siteSlots == nil {
		a.siteSlots = make(chan struct{}, siteProbeWorkers)
	}
	snapshot.slots = a.siteSlots
	if !snapshot.active {
		return snapshot, parent, func() {}
	}
	if a.siteCtx == nil {
		a.siteCtx, a.siteCancel = context.WithCancel(context.Background())
	}
	snapshot.lifetime = a.siteCtx
	ctx, cancel := context.WithCancel(parent)
	stop := context.AfterFunc(snapshot.lifetime, cancel)
	return snapshot, ctx, func() { stop(); cancel() }
}

func (s siteRouting) requestError(ctx context.Context) error {
	if s.lifetime != nil && s.lifetime.Err() != nil {
		return context.Canceled
	}
	return ctx.Err()
}

var nonPublicProbeNetworks = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"),
	netip.MustParsePrefix("100.64.0.0/10"),
	netip.MustParsePrefix("192.0.0.0/24"),
	netip.MustParsePrefix("192.0.2.0/24"),
	netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("198.51.100.0/24"),
	netip.MustParsePrefix("203.0.113.0/24"),
	netip.MustParsePrefix("240.0.0.0/4"),
	netip.MustParsePrefix("::/96"),
	netip.MustParsePrefix("64:ff9b::/96"),
	netip.MustParsePrefix("64:ff9b:1::/48"),
	netip.MustParsePrefix("2001::/32"),
	netip.MustParsePrefix("2001:db8::/32"),
	netip.MustParsePrefix("2002::/16"),
}

func publicProbeAddress(addr netip.Addr) bool {
	addr = addr.Unmap()
	if addr.Zone() != "" || !addr.IsGlobalUnicast() || addr.IsPrivate() {
		return false
	}
	return !slices.ContainsFunc(nonPublicProbeNetworks, func(p netip.Prefix) bool { return p.Contains(addr) })
}

func customSiteTarget(raw string) (siteTarget, error) {
	invalid := errors.New("请输入不含凭据的公网 HTTP 或 HTTPS 网址")
	raw = strings.TrimSpace(raw)
	if len(raw) > 2048 || strings.HasPrefix(raw, "//") {
		return siteTarget{}, invalid
	}
	if !strings.Contains(raw, "://") {
		// A bare IPv6 literal needs brackets when placed in a URL.
		if addr, err := netip.ParseAddr(raw); err == nil && addr.Is6() {
			raw = "[" + raw + "]"
		}
		raw = "https://" + raw
	}
	u, err := url.Parse(raw)
	if err != nil || u.User != nil || u.Opaque != "" || strings.HasSuffix(u.Host, ":") || (u.Scheme != "http" && u.Scheme != "https") {
		return siteTarget{}, invalid
	}
	host := strings.ToLower(strings.TrimSuffix(u.Hostname(), "."))
	if !validHost(host) || strings.Contains(host, "_") {
		return siteTarget{}, invalid
	}
	if ip, err := netip.ParseAddr(host); err == nil {
		if !publicProbeAddress(ip) {
			return siteTarget{}, invalid
		}
		host = ip.Unmap().String()
	} else {
		_, tail, dotted := strings.Cut(host, ".")
		tld := tail[strings.LastIndex(tail, ".")+1:]
		if !dotted || host == "localhost" || strings.HasSuffix(host, ".localhost") ||
			strings.HasSuffix(host, ".local") || tld == "" || tld[0] < 'a' || tld[0] > 'z' ||
			strings.ContainsAny(u.Host, "[]") {
			return siteTarget{}, invalid
		}
	}
	authority := host
	if port := u.Port(); port != "" {
		number, err := strconv.Atoi(port)
		if err != nil || !validPort(number) {
			return siteTarget{}, invalid
		}
		authority = net.JoinHostPort(host, strconv.Itoa(number))
	} else if strings.Contains(host, ":") {
		authority = "[" + host + "]"
	}
	u.Host, u.Fragment, u.RawFragment = authority, "", ""
	return siteTarget{"custom", host, u.String()}, nil
}

func selectSiteTargets(input siteProbeInput) ([]siteTarget, bool, error) {
	if strings.TrimSpace(input.CustomURL) != "" {
		target, err := customSiteTarget(input.CustomURL)
		return []siteTarget{target}, false, err
	}
	if len(input.Targets) == 0 {
		return siteTargets, true, nil
	}
	targets := make([]siteTarget, 0, len(siteTargets))
	seen := make(map[string]bool)
	for _, id := range input.Targets {
		index := slices.IndexFunc(siteTargets, func(target siteTarget) bool { return target.id == id })
		if index < 0 {
			return nil, false, errors.New("未知的检测站点")
		}
		if !seen[id] {
			targets = append(targets, siteTargets[index])
			seen[id] = true
		}
	}
	return targets, false, nil
}

func (a *app) probeSites(parent context.Context, input siteProbeInput) (siteProbeResponse, error) {
	snapshot, ctx, done := a.siteSnapshot(parent)
	defer done()
	if !snapshot.active {
		return siteProbeResponse{}, errSiteProxyStopped
	}
	targets, lookupExit, err := selectSiteTargets(input)
	if err != nil {
		return siteProbeResponse{}, err
	}
	client := siteProbeClient(snapshot.cfg.HTTPPort)
	if run, ok := snapshot.run.(*proxyRuntime); ok {
		// Reuse the built-in proxy's routing without publishing probe hosts in the connection log.
		transport := client.Transport.(*http.Transport)
		transport.Proxy = nil
		transport.DialContext = func(ctx context.Context, _, address string) (net.Conn, error) {
			return a.dialDestination(ctx, address, &run.traffic, false)
		}
	}
	defer client.CloseIdleConnections()
	result := siteProbeResponse{Engine: snapshot.cfg.Engine, Mode: snapshot.cfg.Mode, Results: make([]siteProbeResult, len(targets))}
	var work sync.WaitGroup
	for i, target := range targets {
		work.Go(func() {
			if err := snapshot.takeSlot(ctx); err != nil {
				return
			}
			defer func() { <-snapshot.slots }()
			result.Results[i] = snapshot.probe(ctx, client, target)
		})
	}
	if lookupExit {
		work.Go(func() {
			exitCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
			defer cancel()
			if snapshot.takeSlot(exitCtx) != nil {
				return
			}
			defer func() { <-snapshot.slots }()
			result.Exit = probeSiteExit(exitCtx, client)
			if result.Exit != nil {
				result.Region = result.Exit.Region
			}
		})
	}
	work.Wait()
	if run, ok := snapshot.run.(*mihomoRuntime); ok && snapshot.requestError(ctx) == nil {
		snapshot.fillClashRoutes(ctx, run.controller, result.Results)
	}
	if err := snapshot.requestError(ctx); err != nil {
		return siteProbeResponse{}, err
	}
	return result, nil
}

func (s siteRouting) takeSlot(ctx context.Context) error {
	select {
	case s.slots <- struct{}{}:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func siteProbeClient(port int) *http.Client {
	return &http.Client{
		Timeout:       siteProbeTimeout,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Transport: &http.Transport{
			Proxy: http.ProxyURL(testProxyURL(port)), ResponseHeaderTimeout: 7 * time.Second,
			MaxResponseHeaderBytes: siteProbeBody, DisableCompression: true,
		},
	}
}

func (s siteRouting) probe(parent context.Context, client *http.Client, target siteTarget) (result siteProbeResult) {
	u, _ := url.Parse(target.url)
	host := canonicalHost(u.Hostname())
	result = siteProbeResult{ID: target.id, Name: target.name, Host: host, URL: target.url, State: "error", siteRoute: siteRoute{Chain: []string{}}}
	defer func() { result.CheckedAt = time.Now() }()
	ctx, cancel := context.WithTimeout(parent, siteProbeTimeout)
	defer cancel()

	var addresses []netip.Addr
	if ip, err := netip.ParseAddr(host); err == nil {
		addresses = []netip.Addr{ip}
	} else if target.id == "custom" || (s.cfg.Engine == "https" && s.cfg.Mode != "direct") {
		lookupTimeout := 3 * time.Second
		if target.id == "custom" {
			// Blocked domains often time out locally; keep most of the budget for the proxied request.
			lookupTimeout = 1500 * time.Millisecond
		}
		dnsCtx, stop := context.WithTimeout(ctx, lookupTimeout)
		// Use an absolute DNS name so local search suffixes cannot redirect the check.
		addresses, _ = siteLookup(dnsCtx, "ip", host+".")
		stop()
	}
	// Reject any local answer that points inside the network. An empty local answer is common for
	// domains blocked by the local resolver; the proxy resolves those remotely, so only direct mode
	// (which would dial with the same local resolver) treats it as unresolvable.
	if target.id == "custom" && ((len(addresses) == 0 && s.cfg.Mode == "direct") ||
		slices.ContainsFunc(addresses, func(addr netip.Addr) bool { return !publicProbeAddress(addr) })) {
		result.Reason = siteNonPublicDNS
		return result
	}

	run, clash := s.run.(*mihomoRuntime)
	if !clash {
		node, source := s.localExit()
		if _, err := netip.ParseAddr(host); s.cfg.Engine == "xray" && err != nil {
			addresses = nil // AsIs applies address rules only to literal addresses.
		}
		if xray, ok := s.run.(*xrayRuntime); ok {
			if xray.routing != nil {
				result.siteRoute = xray.routing.siteRoute(s.cfg, host, addresses)
			} else {
				result.siteRoute = localSiteRoute(xray.compiled.decision(s.cfg.Mode, host, addresses), node, source)
			}
		} else {
			decision := s.compiled.decision(s.cfg.Mode, host, addresses)
			if profile, ok := s.cfg.routeProfile(decision); ok {
				node, source = profile.Name, siteSource(s.cfg, profile.Feed)
			}
			result.siteRoute = localSiteRoute(decision, node, source)
		}
	}
	var sourcePort string
	trace := &httptrace.ClientTrace{GotConn: func(info httptrace.GotConnInfo) {
		_, sourcePort, _ = net.SplitHostPort(info.Conn.LocalAddr().String())
	}}
	req, _ := http.NewRequestWithContext(httptrace.WithClientTrace(ctx, trace), http.MethodGet, target.url, nil)
	start := time.Now()
	res, err := client.Do(req)
	result.LatencyMS = time.Since(start).Milliseconds()
	if err != nil {
		result.Reason = "连接失败"
		var timeout net.Error
		if errors.As(err, &timeout) && timeout.Timeout() {
			result.Reason = "超时"
		}
		return result
	}
	defer res.Body.Close()
	result.StatusCode = res.StatusCode
	if clash {
		liveCtx, stop := context.WithTimeout(ctx, 350*time.Millisecond)
		connections, _ := run.controller.connections(liveCtx)
		stop()
		if connection, ok := latestSiteConnection(connections, host, sourcePort); ok {
			result.siteRoute = clashConnectionRoute(connection, s.clashSource())
		}
	}
	body, _ := io.ReadAll(io.LimitReader(res.Body, siteProbeBody))
	result.State, result.Reason = classifySiteResponse(target.id, res.StatusCode, res.Header, string(body))
	return result
}

var disneyRegionPath = regexp.MustCompile(`^/(?:[a-z]{2}(?:-[a-z]{2})?|home)(?:/|$)`)
var disneyGeoMarker = regexp.MustCompile(`\bgeo\b`)

func classifySiteResponse(id string, status int, headers http.Header, body string) (string, string) {
	location := strings.ToLower(headers.Get("Location"))
	var markers strings.Builder
	markers.WriteString(strings.ToLower(body))
	for key, values := range headers {
		markers.WriteByte('\n')
		markers.WriteString(strings.ToLower(key + ":" + strings.Join(values, " ")))
	}
	signals := markers.String()
	region := slices.ContainsFunc([]string{
		"unsupported_country", "country_not_supported", "region_not_supported", "unsupported_region",
		"unsupported region", "not available in your country", "not available in your region",
	}, func(marker string) bool { return strings.Contains(signals, marker) })
	challenge := strings.Contains(signals, "just a moment") || strings.Contains(signals, "cf-mitigated")
	switch id {
	case "google", "youtube":
		if status == 204 || status == 200 {
			return "ok", "可用"
		}
	case "chatgpt":
		if status == 403 && region {
			return "restricted", "地区受限"
		}
		if status == 403 && challenge {
			return "restricted", "可达（CF 质询）"
		}
		if status == 200 || status == 301 || status == 302 {
			if strings.Contains(location, "unsupported") || strings.Contains(location, "blocked") {
				return "restricted", "访问受限"
			}
			return "ok", "可用"
		}
	case "openai":
		if status == 401 || status == 200 {
			return "ok", "可用（地区支持）"
		}
		if status == 403 && region {
			return "restricted", "地区受限"
		}
	case "gemini":
		text := strings.ToLower(body)
		redirect, _ := url.Parse(location)
		if status == 302 && (strings.Contains(location, "/faq") || strings.Contains(location, "available") || strings.Contains(location, "unsupported")) ||
			strings.Contains(text, "not available in") || strings.Contains(text, "isn't available in") ||
			strings.Contains(text, "unsupported_country") {
			return "restricted", "地区受限"
		}
		if status == 200 || status == 302 && redirect != nil && redirect.Hostname() == "accounts.google.com" {
			return "ok", "可用"
		}
	case "claude":
		if status == 451 || status == 302 && strings.Contains(location, "/unavailable") {
			return "restricted", "地区受限"
		}
		if status == 403 && challenge {
			return "restricted", "可达（CF 质询）"
		}
		if status == 200 || status == 302 {
			return "ok", "可用"
		}
	case "github":
		if status == 200 || status == 301 || status == 302 {
			return "ok", "可用"
		}
	case "netflix":
		text := strings.ToLower(body)
		if status == 404 {
			return "restricted", "仅自制剧（非全解锁）"
		}
		if status == 403 || region || strings.Contains(location, "country") ||
			strings.Contains(location+" "+text, "not available") ||
			strings.Contains(location, "not%20available") || strings.Contains(text, "country restriction") ||
			strings.Contains(text, "in your country") || strings.Contains(text, "in this country") ||
			strings.TrimSpace(text) == "country" {
			return "restricted", "地区受限"
		}
		if status == 200 || streamingRedirect(status, location, "netflix.com", func(path string) bool {
			return strings.Contains(path, "/title/") || strings.Contains(path, "/watch/")
		}) {
			return "ok", "完整解锁"
		}
	case "disney":
		text := strings.ToLower(body)
		if status == 403 || status == 451 || strings.Contains(location, "geo") ||
			disneyGeoMarker.MatchString(text) || slices.ContainsFunc([]string{"unavailable", "not available", "not%20available", "unsupported"},
			func(marker string) bool { return strings.Contains(location, marker) || strings.Contains(text, marker) }) {
			return "restricted", "地区受限"
		}
		if status == 200 || streamingRedirect(status, location, "disneyplus.com", disneyRegionPath.MatchString) {
			return "ok", "可用"
		}
	case "custom":
		// Only the redirect path and query can signal a block page; host names are arbitrary.
		next := location
		if redirect, err := url.Parse(location); err == nil {
			next = redirect.EscapedPath() + "?" + redirect.RawQuery
		}
		blocked := strings.Contains(next, "blocked") || strings.Contains(next, "unavailable") ||
			strings.Contains(next, "unsupported")
		if status >= 200 && status < 300 || status >= 300 && status < 400 && !blocked {
			return "ok", "可用"
		}
	}
	if status >= 300 && status < 500 {
		if status < 400 || status == 429 {
			return "restricted", "访问受限"
		}
		return "restricted", fmt.Sprintf("访问受限（HTTP %d）", status)
	}
	return "error", fmt.Sprintf("连接异常（HTTP %d）", status)
}

func streamingRedirect(status int, location, domain string, matchPath func(string) bool) bool {
	if status != 301 && status != 302 && status != 303 && status != 307 && status != 308 {
		return false
	}
	next, err := url.Parse(location)
	if err != nil || next.Scheme != "" && next.Scheme != "https" {
		return false
	}
	host := next.Hostname()
	return (host == "" || host == domain || strings.HasSuffix(host, "."+domain)) && matchPath(next.Path)
}

func siteExitBody(ctx context.Context, client *http.Client, endpoint string, timeout time.Duration) []byte {
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil
	}
	res, err := client.Do(req)
	if err != nil {
		return nil
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return nil
	}
	body, err := io.ReadAll(io.LimitReader(res.Body, siteProbeBody+1))
	if err != nil || len(body) > siteProbeBody {
		return nil
	}
	return body
}

func probeSiteExit(ctx context.Context, client *http.Client) *siteExitInfo {
	body := siteExitBody(ctx, client, siteTraceURL, 1500*time.Millisecond)
	info := &siteExitInfo{}
	for _, line := range strings.Split(string(body), "\n") {
		key, value, _ := strings.Cut(strings.TrimSpace(line), "=")
		switch key {
		case "ip":
			if addr, err := netip.ParseAddr(value); err == nil && addr.Zone() == "" {
				info.IP = addr.Unmap().String()
			}
		case "loc":
			if len(value) == 2 && value[0] >= 'A' && value[0] <= 'Z' && value[1] >= 'A' && value[1] <= 'Z' {
				info.Region = value
			}
		}
	}
	if info.IP == "" {
		if info.Region == "" {
			return nil
		}
		return info
	}
	var detail struct {
		Success    bool   `json:"success"`
		IP         string `json:"ip"`
		City       string `json:"city"`
		Connection struct {
			ISP string `json:"isp"`
			ASN uint32 `json:"asn"`
		} `json:"connection"`
	}
	body = siteExitBody(ctx, client, siteExitURL, 2500*time.Millisecond)
	if json.Unmarshal(body, &detail) == nil && detail.Success {
		// The two requests can follow different routing rules.
		if addr, err := netip.ParseAddr(detail.IP); err == nil && addr.Unmap().String() == info.IP {
			info.City = detail.City
			info.ISP = detail.Connection.ISP
			if detail.Connection.ASN != 0 {
				info.ASN = "AS" + strconv.FormatUint(uint64(detail.Connection.ASN), 10)
			}
		}
	}
	return info
}

func siteSource(cfg Config, feedID string) string {
	if feed, ok := cfg.feed(feedID); ok {
		return feed.Name
	}
	return "手动节点"
}

func (s siteRouting) localExit() (string, string) {
	if s.cfg.Engine == "xray" {
		if run, ok := s.run.(*xrayRuntime); ok {
			if run.routing != nil {
				target := run.routing.resolve(run.routing.policy.main)
				route := xraySiteRoute(s.cfg, target, "")
				return route.ExitNode, route.Source
			}
			return run.nodeName, siteSource(s.cfg, run.nodeFeed)
		}
		return "", ""
	}
	if p, ok := s.cfg.profile(s.cfg.Active); ok {
		return p.Name, siteSource(s.cfg, p.Feed)
	}
	return "", ""
}

func (s siteRouting) clashSource() string {
	return s.cfg.clashFeed(s.cfg.Engine).Name
}

func localSiteRoute(decision ruleDecision, node, source string) siteRoute {
	route := siteRoute{
		Mode: decision.Action, Rule: decision.Rule, Attribution: "local",
		RuleType: decision.match.kind, RuleValue: decision.match.value, RuleLayer: decision.match.source,
		RuleID: decision.match.id, RuleFeedID: decision.feedID,
	}
	switch decision.Action {
	case "direct":
		route.ExitNode = "DIRECT"
	case "reject":
		route.ExitNode = "REJECT"
	default:
		route.ExitNode, route.Source = node, source
	}
	route.Chain = []string{}
	if route.ExitNode != "" {
		route.Chain = append(route.Chain, route.ExitNode)
	}
	return route
}

func siteRuleLabel(rule, payload string) string {
	payload = publicRulePayload(rule, payload)
	if payload == "" {
		return rule
	}
	return rule + " · " + payload
}

func clashPort(raw []byte) string {
	if string(raw) == "null" {
		return ""
	}
	return strings.Trim(string(raw), "\"")
}

func latestSiteConnection(connections []mihomoConnection, host, sourcePort string) (mihomoConnection, bool) {
	var latest mihomoConnection
	found := false
	for _, c := range connections {
		target := firstName(c.Metadata.Host, c.Metadata.DestinationIP)
		port := clashPort(c.Metadata.SourcePort)
		if len(c.Chains) == 0 || !strings.EqualFold(canonicalHost(target), host) || (sourcePort != "" && port != "" && port != sourcePort) {
			continue
		}
		if !found || c.Start.After(latest.Start) {
			latest, found = c, true
		}
	}
	return latest, found
}

func clashConnectionRoute(c mihomoConnection, source string) siteRoute {
	chain := append([]string{}, c.Chains...)
	slices.Reverse(chain)
	result := clashSiteRoute(chain, siteRuleLabel(c.Rule, c.RulePayload), source, "live", "")
	result.RuleType = c.Rule
	result.RuleValue = publicRulePayload(c.Rule, c.RulePayload)
	return result
}

func clashSiteRoute(chain []string, rule, source, attribution, proxyType string) siteRoute {
	result := siteRoute{Chain: chain, Rule: rule, Attribution: attribution}
	if len(chain) == 0 {
		return result
	}
	result.ExitNode = chain[len(chain)-1]
	switch strings.ToUpper(result.ExitNode) {
	case "DIRECT", "PASS", "直连":
		result.Mode = "direct"
	case "REJECT", "REJECT-DROP", "BLOCK", "拒绝":
		result.Mode = "reject"
	default:
		switch strings.ToLower(proxyType) {
		case "direct", "pass":
			result.Mode = "direct"
		case "reject", "rejectdrop", "block":
			result.Mode = "reject"
		default:
			result.Mode, result.Source = "proxy", source
		}
	}
	return result
}

func (s siteRouting) fillClashRoutes(parent context.Context, controller *mihomoController, results []siteProbeResult) {
	if !slices.ContainsFunc(results, func(r siteProbeResult) bool {
		return r.Attribution == "" && r.Reason != siteNonPublicDNS
	}) {
		return
	}
	ctx, cancel := context.WithTimeout(parent, time.Second)
	defer cancel()
	var proxies map[string]mihomoProxy
	var rules []mihomoRule
	var requests sync.WaitGroup
	requests.Go(func() { proxies, _ = controller.proxies(ctx) })
	if s.cfg.Mode == "rule" {
		requests.Go(func() { rules, _ = controller.rules(ctx) })
	}
	requests.Wait()
	for i := range results {
		result := &results[i]
		if result.Attribution == "" && result.Reason != siteNonPublicDNS {
			result.siteRoute = resolveClashSiteRoute(s.cfg.Mode, result.Host, s.clashSource(), rules, proxies)
		}
	}
}

func resolveClashSiteRoute(mode, host, source string, rules []mihomoRule, proxies map[string]mihomoProxy) siteRoute {
	var target, label, ruleType, ruleValue string
	switch mode {
	case "direct":
		target, label = "DIRECT", "全局直连"
	case "global":
		target, label = "GLOBAL", "全局代理"
	default:
		for _, rule := range rules {
			if !siteRuleMatches(rule, host) {
				continue
			}
			target, label = rule.Proxy, siteRuleLabel(rule.Type, rule.Payload)
			ruleType, ruleValue = rule.Type, publicRulePayload(rule.Type, rule.Payload)
			break
		}
	}
	chain := []string{}
	seen := make(map[string]bool)
	for target != "" {
		if seen[target] {
			return siteRoute{Chain: chain, Rule: label, Attribution: "inferred"}
		}
		seen[target] = true
		chain = append(chain, target)
		item := proxies[target]
		if item.Now == "" {
			if strings.EqualFold(target, "GLOBAL") || len(item.All) != 0 {
				return siteRoute{Chain: chain, Rule: label, Attribution: "inferred"}
			}
			route := clashSiteRoute(chain, label, source, "inferred", item.Type)
			route.RuleType, route.RuleValue = ruleType, ruleValue
			return route
		}
		target = item.Now
	}
	return siteRoute{Chain: chain, Rule: label, Attribution: "inferred"}
}

func siteRuleMatches(rule mihomoRule, host string) bool {
	payload := canonicalHost(rule.Payload)
	kind := strings.NewReplacer("-", "", "_", "").Replace(strings.ToUpper(rule.Type))
	switch kind {
	case "DOMAIN":
		return payload != "" && host == payload
	case "DOMAINSUFFIX":
		payload = strings.TrimPrefix(payload, ".")
		return payload != "" && (host == payload || strings.HasSuffix(host, "."+payload))
	case "DOMAINKEYWORD":
		return payload != "" && strings.Contains(host, payload)
	case "MATCH", "FINAL":
		return true
	}
	return false
}

type siteConnection struct {
	ID              string    `json:"id,omitempty"`
	Host            string    `json:"host"`
	DestinationPort string    `json:"destination_port,omitempty"`
	Network         string    `json:"network,omitempty"`
	Process         string    `json:"process,omitempty"`
	Upload          int64     `json:"upload"`
	Download        int64     `json:"download"`
	Start           time.Time `json:"start"`
	Error           string    `json:"error,omitempty"`
	siteRoute
}

type siteConnectionsResponse struct {
	Supported   bool             `json:"supported"`
	Running     bool             `json:"running"`
	Engine      string           `json:"engine"`
	Mode        string           `json:"mode"`
	ActiveNode  string           `json:"active_node,omitempty"`
	Source      string           `json:"source,omitempty"`
	Connections []siteConnection `json:"connections"`
	Recent      []siteConnection `json:"recent"`
}

func (a *app) siteConnections(parent context.Context) (siteConnectionsResponse, error) {
	snapshot, ctx, done := a.siteSnapshot(parent)
	defer done()
	result := siteConnectionsResponse{
		Running: snapshot.active, Engine: snapshot.cfg.Engine, Mode: snapshot.cfg.Mode,
		Connections: []siteConnection{}, Recent: []siteConnection{},
	}
	if run, ok := snapshot.run.(*mihomoRuntime); ok && snapshot.active {
		result.Supported = true
		connections, err := run.controller.connections(ctx)
		if err != nil {
			return result, err
		}
		slices.SortStableFunc(connections, func(a, b mihomoConnection) int { return b.Start.Compare(a.Start) })
		for _, c := range connections[:min(100, len(connections))] {
			route := clashConnectionRoute(c, snapshot.clashSource())
			route.RuleFeedID = snapshot.cfg.sourceID()
			result.Connections = append(result.Connections, siteConnection{
				ID: c.ID, Host: firstName(c.Metadata.Host, c.Metadata.DestinationIP),
				DestinationPort: clashPort(c.Metadata.DestinationPort), Network: c.Metadata.Network,
				Process: c.processName(),
				Upload:  c.Upload, Download: c.Download, Start: c.Start,
				siteRoute: route,
			})
		}
		return result, snapshot.requestError(ctx)
	}
	if snapshot.active {
		result.ActiveNode, result.Source = snapshot.localExit()
		if snapshot.cfg.Mode == "direct" {
			result.ActiveNode, result.Source = "DIRECT", ""
		}
	}
	if snapshot.cfg.Engine == "https" {
		for _, entry := range slices.Backward(a.logs.list()) {
			if entry.Target == "" || (entry.Level != "DIRECT" && entry.Level != "PROXY" && entry.connectionError == "") {
				continue
			}
			result.Recent = append(result.Recent, siteConnection{
				Host: entry.Target, Start: entry.At, siteRoute: entry.route, Error: entry.connectionError,
			})
			if len(result.Recent) == 50 {
				break
			}
		}
	}
	return result, snapshot.requestError(ctx)
}
