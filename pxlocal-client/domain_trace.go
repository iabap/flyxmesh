package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"maps"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

type domainTraceResponse struct {
	Domain      string               `json:"domain"`
	URL         string               `json:"url"`
	Engine      string               `json:"engine"`
	Mode        string               `json:"mode"`
	CheckedAt   time.Time            `json:"checked_at"`
	TotalMS     int64                `json:"total_ms"`
	OK          bool                 `json:"ok"`
	FailedStage string               `json:"failed_stage"`
	DNS         domainTraceDNS       `json:"dns"`
	Rule        domainTraceRule      `json:"rule"`
	Route       domainTraceRoute     `json:"route"`
	Handshake   domainTraceHandshake `json:"handshake"`
}

type domainTraceDNS struct {
	Status    string   `json:"status"`
	IPs       []string `json:"ips"`
	LatencyMS int64    `json:"latency_ms"`
	Warning   string   `json:"warning"`
	Error     string   `json:"error"`
}

type domainTraceRule struct {
	Status    string `json:"status"`
	Rule      string `json:"rule"`
	RuleType  string `json:"rule_type"`
	RuleValue string `json:"rule_value"`
	Layer     string `json:"layer"`
	Action    string `json:"action"`
	Target    string `json:"target"`
	Estimated bool   `json:"estimated"`
}

type domainTraceRoute struct {
	Status    string   `json:"status"`
	Chain     []string `json:"chain"`
	ExitNode  string   `json:"exit_node"`
	Protocol  string   `json:"protocol"`
	Estimated bool     `json:"estimated"`
	reason    string
}

type domainTraceHandshake struct {
	Status      string `json:"status"`
	StageDetail string `json:"stage_detail"`
	HTTPStatus  int    `json:"http_status"`
	LatencyMS   int64  `json:"latency_ms"`
	Error       string `json:"error"`
}

func resolveDomainTrace(ctx context.Context, host, mode string) (domainTraceDNS, []netip.Addr) {
	start := time.Now()
	var addresses []netip.Addr
	var err error
	if addr, parseErr := netip.ParseAddr(host); parseErr == nil {
		addresses = []netip.Addr{addr}
	} else {
		dnsCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
		defer cancel()
		addresses, err = siteLookup(dnsCtx, "ip", host+".")
	}
	result := domainTraceDNS{Status: "ok", IPs: []string{}, LatencyMS: time.Since(start).Milliseconds()}
	var public []netip.Addr
	for _, address := range addresses {
		address = address.Unmap()
		if ip := address.String(); len(result.IPs) < 4 && !slices.Contains(result.IPs, ip) {
			result.IPs = append(result.IPs, ip)
		}
		if publicProbeAddress(address) && !slices.Contains(public, address) {
			public = append(public, address)
		}
	}
	if err == nil && len(addresses) != 0 && !slices.ContainsFunc(addresses, func(ip netip.Addr) bool { return !publicProbeAddress(ip) }) {
		return result, public
	}
	reason := "本地 DNS 返回空结果"
	if err != nil {
		var networkError net.Error
		if errors.Is(err, context.DeadlineExceeded) || errors.As(err, &networkError) && networkError.Timeout() {
			reason = "本地 DNS 解析超时"
		} else {
			reason = "本地 DNS 解析失败：" + displayError(err)
		}
	} else if len(addresses) != 0 {
		reason = "本地 DNS 返回非公网地址，可能使用了 Fake-IP 或本地拦截"
	}
	if mode == "direct" {
		result.Status, result.Error = "error", reason
		return result, nil
	}
	result.Status, result.Warning = "warn", reason+"。继续检查代理链路。"
	return result, public
}

func (a *app) traceDomain(parent context.Context, raw string) (result domainTraceResponse, err error) {
	target, err := customSiteTarget(raw)
	if err != nil {
		return result, err
	}
	start := time.Now()
	snapshot, ctx, done := a.siteSnapshot(parent)
	defer done()
	result = domainTraceResponse{
		Domain: target.name, URL: target.url, Engine: snapshot.cfg.Engine, Mode: snapshot.cfg.Mode,
		DNS: domainTraceDNS{Status: "skipped", IPs: []string{}}, Route: domainTraceRoute{Chain: []string{}},
		Handshake: domainTraceHandshake{Status: "skipped"},
	}
	defer func() {
		result.CheckedAt, result.TotalMS = time.Now(), time.Since(start).Milliseconds()
	}()
	if err := snapshot.takeSlot(ctx); err != nil {
		return result, err
	}
	defer func() { <-snapshot.slots }()
	dns, addresses := resolveDomainTrace(ctx, target.name, snapshot.cfg.Mode)
	result.DNS = dns
	if dns.Status == "error" {
		result.FailedStage, result.Handshake.StageDetail = "dns", dns.Error
		return result, nil
	}
	if err := snapshot.requestError(ctx); err != nil {
		return result, err
	}
	run, clash := snapshot.run.(*mihomoRuntime)
	var proxies map[string]mihomoProxy
	var profile Profile
	if supportsTUN(snapshot.cfg.Engine) && snapshot.cfg.Mode != "direct" {
		result.Rule, result.Route, proxies = a.traceClashRoute(ctx, snapshot.cfg, run, target.name, addresses)
	} else {
		result.Rule, result.Route, profile = a.traceLocalRoute(snapshot, target.name, addresses)
	}
	estimated := snapshot.cfg.Engine != "https" && snapshot.cfg.Mode != "direct"
	result.Rule.Estimated, result.Route.Estimated = estimated, estimated
	if result.Rule.Action == "reject" && !estimated {
		result.FailedStage, result.Handshake.StageDetail = "rule", "规则已拦截"
		return result, nil
	}
	if !snapshot.active && snapshot.cfg.Mode != "direct" {
		result.Route.Status = "error"
		result.FailedStage, result.Handshake.StageDetail = "route", "请先启动代理后再进行诊断"
		return result, nil
	}
	if result.Route.Status == "reject" && !estimated {
		result.FailedStage, result.Handshake.StageDetail = "route", "策略链出口已拦截"
		return result, nil
	}
	if result.Route.Status == "error" && !estimated {
		result.FailedStage, result.Handshake.StageDetail = "route", firstName(result.Route.reason, "无法找到有效出口")
		return result, nil
	}
	if estimated && result.Route.Status != "ok" {
		result.Route.Status = "warn"
	}
	result.Handshake = traceDomainHandshake(ctx, target, snapshot, addresses, result.Route, profile, func(port string) {
		if !clash || port == "" {
			return
		}
		liveCtx, cancel := context.WithTimeout(ctx, 350*time.Millisecond)
		defer cancel()
		connections, _ := run.controller.connections(liveCtx)
		connections = slices.DeleteFunc(connections, func(conn mihomoConnection) bool {
			return clashPort(conn.Metadata.SourcePort) != port || conn.Start.Before(start)
		})
		if connection, found := latestSiteConnection(connections, target.name, port); found {
			result.Rule, result.Route = reconcileTraceConnection(snapshot.cfg, result.Rule, connection, proxies)
		}
	})
	if err := snapshot.requestError(ctx); err != nil {
		return result, err
	}
	if result.Handshake.Status == "error" {
		result.FailedStage = "handshake"
	} else {
		result.OK = true
	}
	return result, nil
}

func traceLayer(mode string, decision ruleDecision) string {
	switch {
	case decision.Rule == "局域网保护":
		return "bypass"
	case mode != "rule":
		return "mode"
	case decision.match.source != "":
		return decision.match.source
	default:
		return "fallback"
	}
}

func traceRule(decision ruleDecision, mode string) domainTraceRule {
	result := domainTraceRule{Status: "ok", Rule: decision.Rule, RuleValue: decision.match.value,
		Layer: traceLayer(mode, decision), Action: decision.Action, Target: decision.Target}
	if decision.match.kind != "" {
		result.RuleType = clashRuleTypeName(decision.match.kind, decision.match.value)
	}
	if decision.Action == "reject" {
		result.Status = "reject"
	}
	return result
}

func traceExit(chain []string, exit, protocol, action string) domainTraceRoute {
	result := domainTraceRoute{Status: "ok", Chain: chain, ExitNode: exit, Protocol: protocol}
	switch {
	case exit == "":
		result.Status = "error"
	case action == "reject":
		result.Status = "reject"
	}
	if result.Chain == nil {
		result.Chain = []string{}
	}
	return result
}

func (a *app) traceLocalRoute(snapshot siteRouting, host string, addresses []netip.Addr) (domainTraceRule, domainTraceRoute, Profile) {
	cfg, compiled := snapshot.cfg, snapshot.compiled
	if cfg.Mode == "direct" {
		rule := traceRule(rules{}.decision("direct", host, addresses), "direct")
		rule.Target = "DIRECT"
		return rule, traceExit([]string{"DIRECT"}, "DIRECT", "direct", "direct"), Profile{}
	}
	if cfg.Engine == "xray" {
		if _, err := netip.ParseAddr(host); err != nil {
			addresses = nil
		}
		if run, ok := snapshot.run.(*xrayRuntime); ok && run.routing != nil && cfg.Mode == "rule" {
			route := run.routing.siteRoute(cfg, host, addresses)
			decision := run.compiled.decision(cfg.Mode, host, addresses)
			if !decision.Private.IsValid() && decision.match.source == "" && route.Rule != "局域网保护" {
				decision.Action = route.Mode
			}
			rule := traceRule(decision, cfg.Mode)
			rule.Rule = route.Rule
			protocol := route.Mode
			if len(route.Chain) != 0 {
				rule.Target = route.Chain[0]
				if node := run.routing.policy.nodes[route.ExitNode]; node.Protocol != "" {
					protocol = node.Protocol
				}
			}
			return rule, traceExit(route.Chain, route.ExitNode, protocol, route.Mode), Profile{}
		}
	}
	decision := compiled.decision(cfg.Mode, host, addresses)
	rule := traceRule(decision, cfg.Mode)
	profile, _ := cfg.routeProfile(decision)
	node, protocol := profile.Name, profile.Protocol
	if cfg.Engine == "xray" {
		active := selectedXrayNode(cfg.XrayActive, a.xrayNodes(cfg))
		node, protocol = active.Name, active.Protocol
	} else if node != "" && protocol == "" {
		protocol = "https"
	}
	route := localSiteRoute(decision, node, "")
	if rule.Target == "" || decision.match.source != "custom" {
		rule.Target = route.ExitNode
	}
	if route.Mode != "proxy" {
		protocol = route.Mode
	}
	return rule, traceExit(route.Chain, route.ExitNode, protocol, route.Mode), profile
}

func (a *app) traceClashRoute(ctx context.Context, cfg Config, run *mihomoRuntime, host string, addresses []netip.Addr) (domainTraceRule, domainTraceRoute, map[string]mihomoProxy) {
	var proxies map[string]mihomoProxy
	var liveRules []mihomoRule
	if run != nil {
		liveCtx, cancel := context.WithTimeout(ctx, 800*time.Millisecond)
		defer cancel()
		var work sync.WaitGroup
		work.Go(func() { proxies, _ = run.controller.proxies(liveCtx) })
		if cfg.Engine == "mihomo" && cfg.Mode == "rule" {
			work.Go(func() { liveRules, _ = run.controller.rules(liveCtx) })
		}
		work.Wait()
	}
	if len(proxies) == 0 {
		proxies, _ = a.offlineClashProxies(cfg)
	}
	var matched mihomoRule
	feed := cfg.clashFeed(cfg.Engine)
	body, err := a.readClashFeed(cfg.Engine, feed)
	if cfg.Engine == "mihomo" {
		config, _ := readMihomoYAML(body)
		filterMihomoNodes(config, feed.ExcludeKeywords)
		fallback := mihomoProxyTarget(config)
		if cfg.Mode == "global" {
			if len(proxies["GLOBAL"].All) != 0 {
				fallback = "GLOBAL"
			}
			matched = mihomoRule{Proxy: fallback}
		} else {
			if len(liveRules) == 0 && err == nil {
				generated, _ := mihomoRuntimeYAML(body, cfg, "", "")
				config, _ = readMihomoYAML(generated)
				rows, _ := config["rules"].([]any)
				for _, value := range rows {
					line, _ := value.(string)
					kind, payload, target := clashRuleParts(line)
					liveRules = append(liveRules, mihomoRule{Type: kind, Payload: payload, Proxy: target})
				}
			}
			matched = mihomoRule{Proxy: "DIRECT"}
			for _, rule := range liveRules {
				if traceClashRuleMatches(rule, host, addresses) {
					matched = rule
					break
				}
			}
		}
	} else if err == nil {
		generated, _ := singboxRuntimeJSON(body, cfg, "", "")
		config, _ := readSingboxJSON(generated)
		route, _ := config["route"].(map[string]any)
		matched = mihomoRule{Type: "FINAL", Proxy: stringField(route, "final")}
		outbounds, _ := config["outbounds"].([]any)
		for _, value := range outbounds {
			entry, _ := value.(map[string]any)
			tag := stringField(entry, "tag")
			if tag == "" {
				continue
			}
			if proxies == nil {
				proxies = make(map[string]mihomoProxy)
			}
			if proxies[tag].Type == "" {
				proxies[tag] = mihomoProxy{Type: clashGroupType(stringField(entry, "type"))}
			}
			if matched.Proxy == "" {
				matched.Proxy = tag
			}
		}
		original, _ := route["rules"].([]any)
		for _, value := range original {
			entry, _ := value.(map[string]any)
			if target := stringField(entry, "outbound"); target != "" || entry["action"] == "reject" {
				if ok, kind, payload := traceSingboxMatch(entry, cfg.Mode, host, addresses); ok {
					if entry["action"] == "reject" {
						target = "REJECT"
					}
					matched = mihomoRule{Type: kind, Payload: payload, Proxy: target}
					break
				}
			}
		}
	}
	rule := traceClashRule(cfg, matched, proxies)
	route := traceClashChain(rule.Target, proxies)
	return rule, route, proxies
}

func traceClashRuleMatches(rule mihomoRule, host string, addresses []netip.Addr) bool {
	if siteRuleMatches(rule, host) {
		return true
	}
	compiled, ok := compileClashFeedRule(canonicalFeedRuleType(rule.Type), rule.Payload, "")
	return ok && compiled.matches(host, addresses)
}

func traceSingboxMatch(entry map[string]any, mode, host string, addresses []netip.Addr) (bool, string, string) {
	test := maps.Clone(entry)
	var kind, payload string
	matches := true
	if expected := stringField(entry, "clash_mode"); expected != "" && expected != mode {
		matches = false
	}
	delete(test, "clash_mode")
	if entry["ip_is_private"] == true {
		matches = matches && slices.ContainsFunc(addresses, privateAddress)
		kind = "IP-PRIVATE"
	}
	delete(test, "ip_is_private")
	domainMatch, hasDomain := false, false
	for _, field := range singboxOverrideFields {
		switch field.key {
		case "domain", "domain_suffix", "domain_keyword", "ip_cidr":
		default:
			continue
		}
		values := singboxStringList(entry[field.key])
		if len(values) == 0 {
			continue
		}
		delete(test, field.key)
		domain := field.key != "ip_cidr"
		hasDomain = hasDomain || domain
		found := false
		for _, value := range values {
			label, canonical, _ := strings.Cut(feedRuleKey(field.kind, value), ",")
			if traceClashRuleMatches(mihomoRule{Type: label, Payload: canonical}, host, addresses) {
				found, kind, payload = true, label, canonical
				break
			}
		}
		if domain {
			domainMatch = domainMatch || found
		} else {
			matches = matches && found
		}
	}
	if hasDomain {
		matches = matches && domainMatch
	}
	if children, ok := entry["rules"].([]any); ok {
		all := entry["mode"] == "and"
		matchChildren := all
		for _, child := range children {
			sub, _ := child.(map[string]any)
			matched, label, value := traceSingboxMatch(sub, mode, host, addresses)
			if matched && label != "" {
				kind, payload = label, value
			}
			if all {
				matchChildren = matchChildren && matched
			} else {
				matchChildren = matchChildren || matched
			}
		}
		matches = matches && matchChildren
		delete(test, "rules")
	}
	if singboxHasMatch(test) {
		return false, "", ""
	}
	if entry["invert"] == true {
		matches = !matches
	}
	return matches, kind, payload
}

func traceClashAction(target, protocol string) string {
	if strings.EqualFold(target, "PASS") || strings.EqualFold(target, "COMPATIBLE") {
		return "direct"
	}
	switch strings.ToLower(protocol) {
	case "direct", "pass", "compatible":
		return "direct"
	case "reject", "rejectdrop", "block":
		return "reject"
	}
	return clashTargetAction(target)
}

func traceClashRule(cfg Config, matched mihomoRule, proxies map[string]mihomoProxy) domainTraceRule {
	value := publicRulePayload(matched.Type, matched.Payload)
	kind := canonicalFeedRuleType(matched.Type)
	layer, label := "feed", siteRuleLabel(kind, value)
	switch {
	case cfg.Mode == "global":
		label, layer = "全局代理", "mode"
	case kind == "" || kind == "MATCH" || kind == "FINAL":
		label, layer = "未命中订阅规则", "fallback"
	case kind == "IP-PRIVATE":
		label, layer = "局域网保护", "bypass"
	default:
		key := feedRuleKey(kind, value)
		for _, rule := range cfg.CustomRules {
			if rule.Enabled && rule.normalize() == nil && key == feedRuleKey(clashRuleTypeName(rule.Type, rule.Value), rule.Value) {
				layer = "custom"
				break
			}
		}
	}
	action, status := traceClashAction(matched.Proxy, proxies[matched.Proxy].Type), "ok"
	if action == "reject" {
		status = "reject"
	}
	return domainTraceRule{Status: status, Rule: label, RuleType: kind, RuleValue: value,
		Layer: layer, Action: action, Target: matched.Proxy}
}

func traceClashChain(target string, proxies map[string]mihomoProxy) domainTraceRoute {
	chain := []string{}
	seen := make(map[string]bool)
	for target != "" {
		if seen[target] || len(chain) >= 128 {
			route := traceExit(chain, "", "", "")
			route.reason = "策略组存在循环引用或超出最大追踪深度"
			return route
		}
		seen[target] = true
		chain = append(chain, target)
		proxy := proxies[target]
		if proxy.Now != "" {
			target = proxy.Now
			continue
		}
		if len(proxy.All) != 0 {
			target = proxy.All[0]
			continue
		}
		if proxy.Type == "" && !protectedProxyName(target) {
			break
		}
		action := traceClashAction(target, proxy.Type)
		return traceExit(chain, target, firstName(strings.ToLower(proxy.Type), action), action)
	}
	return traceExit(chain, "", "", "")
}

func reconcileTraceConnection(cfg Config, previous domainTraceRule, conn mihomoConnection, proxies map[string]mihomoProxy) (domainTraceRule, domainTraceRoute) {
	live := clashConnectionRoute(conn, "")
	rule := previous
	if conn.Rule != "" {
		rule = traceClashRule(cfg, mihomoRule{Type: conn.Rule, Payload: conn.RulePayload, Proxy: live.Chain[0]}, proxies)
	}
	protocol := strings.ToLower(proxies[live.ExitNode].Type)
	action := traceClashAction(live.ExitNode, protocol)
	return rule, traceExit(live.Chain, live.ExitNode, firstName(protocol, action), action)
}

func traceDomainHandshake(ctx context.Context, target siteTarget, snapshot siteRouting, addresses []netip.Addr, route domainTraceRoute, profile Profile, reconcile func(string)) (result domainTraceHandshake) {
	if len(addresses) == 0 && route.Protocol == "direct" {
		return domainTraceHandshake{Status: "error", StageDetail: siteNonPublicDNS, Error: "直连需要公网地址"}
	}
	client := siteProbeClient(snapshot.cfg.HTTPPort)
	transport := client.Transport.(*http.Transport)
	defer client.CloseIdleConnections()
	ctx, cancel := context.WithTimeout(ctx, siteProbeTimeout)
	defer cancel()
	var port atomic.Pointer[string]
	proxiedCore := snapshot.cfg.Mode != "direct" && snapshot.cfg.Engine != "https"
	if proxiedCore {
		transport.DialContext = func(ctx context.Context, network, address string) (net.Conn, error) {
			dialer := net.Dialer{Timeout: connectTimeout}
			conn, err := dialer.DialContext(ctx, network, address)
			if err != nil {
				return nil, fmt.Errorf("连接本地代理失败：%w", err)
			}
			_, sourcePort, _ := net.SplitHostPort(conn.LocalAddr().String())
			port.Store(&sourcePort)
			return conn, nil
		}
	} else {
		transport.Proxy = nil
		transport.DialContext = func(ctx context.Context, network, address string) (net.Conn, error) {
			if route.Protocol != "direct" {
				conn, _, err := upstreamConnect(ctx, profile, address)
				if err != nil {
					return nil, fmt.Errorf("上游代理连接失败：%w", err)
				}
				return conn, nil
			}
			return dialTracePublic(ctx, network, address, addresses)
		}
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, target.url, nil)
	if err != nil {
		return domainTraceHandshake{Status: "error", StageDetail: "无效的检测请求", Error: displayError(err)}
	}
	start := time.Now()
	response, err := client.Do(request)
	result.LatencyMS = time.Since(start).Milliseconds()
	if sourcePort := port.Load(); sourcePort != nil {
		reconcile(*sourcePort)
	}
	if err != nil {
		result.Status, result.StageDetail, result.Error = "error", traceHandshakeError(err), displayError(err)
		return result
	}
	defer response.Body.Close()
	result.Status, result.StageDetail, result.HTTPStatus = "ok", "已收到目标服务器响应", response.StatusCode
	if response.StatusCode == http.StatusProxyAuthRequired ||
		proxiedCore && strings.HasPrefix(target.url, "http://") && response.StatusCode == http.StatusBadGateway {
		result.Status, result.StageDetail, result.Error = "error", "代理错误", response.Status
	} else if response.StatusCode >= 400 && response.StatusCode < 500 {
		result.Status, result.StageDetail = "restricted", fmt.Sprintf("连接成功，访问受限（HTTP %d）", response.StatusCode)
	}
	return result
}

func dialTracePublic(ctx context.Context, network, address string, addresses []netip.Addr) (net.Conn, error) {
	_, port, err := net.SplitHostPort(address)
	if err != nil {
		return nil, err
	}
	err = errors.New(siteNonPublicDNS)
	dialer := net.Dialer{Timeout: connectTimeout}
	for _, ip := range addresses {
		if !publicProbeAddress(ip) {
			continue
		}
		var conn net.Conn
		conn, err = dialer.DialContext(ctx, network, net.JoinHostPort(ip.String(), port))
		if err == nil {
			return conn, nil
		}
	}
	return nil, err
}

func traceHandshakeError(err error) string {
	var timeout net.Error
	var cert *tls.CertificateVerificationError
	var invalid x509.CertificateInvalidError
	var record tls.RecordHeaderError
	var dns *net.DNSError
	text := strings.ToLower(err.Error())
	switch {
	case errors.Is(err, context.DeadlineExceeded), errors.As(err, &timeout) && timeout.Timeout(), strings.Contains(text, "超时"):
		return "连接超时"
	case errors.Is(err, syscall.ECONNREFUSED):
		return "连接被拒绝"
	case errors.As(err, &dns) && strings.Contains(text, "代理"):
		return "代理错误"
	case errors.As(err, &cert), errors.As(err, &invalid), errors.As(err, &record),
		strings.Contains(text, "tls:"), strings.Contains(text, "x509:"), strings.Contains(text, "tls 握手"):
		return "TLS 握手失败"
	case strings.Contains(text, "代理"), strings.Contains(text, "proxy"), strings.Contains(text, "bad gateway"),
		strings.Contains(text, "service unavailable"):
		return "代理错误"
	case strings.Contains(text, siteNonPublicDNS):
		return siteNonPublicDNS
	default:
		return "连接失败"
	}
}
