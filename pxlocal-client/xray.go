package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"sync/atomic"
	"time"
)

type xrayRuntime struct {
	process         *mihomoProcess
	configPath      string
	nodeName        string
	nodeFeed        string
	hasPolicyGroups bool
	routing         *xrayRouting
	compiled        rules
	traffic         atomic.Pointer[trafficRate]
	counters        sessionCounters
}

func (r *xrayRuntime) close() {
	r.process.stop()
	_ = os.Remove(r.configPath)
}

// Xray mode changes are handled as transactional restarts by updateConfig.
func (*xrayRuntime) setMode(string) error {
	return errors.New("Xray 切换模式需重新加载配置")
}

func (a *app) xrayNodes(c Config) []xrayNode {
	feed, _ := c.feed(c.sourceID())
	if nodes := a.readXrayNodes(feed); nodes != nil {
		return nodes
	}
	return []xrayNode{}
}

func (a *app) xrayFeedForNode(c Config, id string) string {
	if id == "" {
		return ""
	}
	for _, feed := range c.Feeds {
		for _, node := range a.readXrayNodes(feed) {
			if node.ID == id {
				return feed.ID
			}
		}
	}
	return ""
}

func (a *app) readXrayNodes(feed Feed) []xrayNode {
	if !safeProfileID(feed.ID) || !safeProfileID(feed.Base64) {
		return nil
	}
	body, err := readProfileFile(a.cachePath(feed.ID, feed.Base64, ".txt"))
	if err != nil {
		return nil
	}
	nodes, _ := parseXraySubscription(body, feed.ID)
	filter := compileExcludeKeywords(feed.ExcludeKeywords)
	return slices.DeleteFunc(nodes, func(node xrayNode) bool { return filter.matches(node.Name) })
}

func (a *app) xrayAssets() (dir string, hasGeosite, hasGeoip bool) {
	dir = a.coreDir()
	if absolute, err := filepath.Abs(dir); err == nil {
		dir = absolute
	}
	isFile := func(name string) bool {
		info, err := os.Stat(filepath.Join(dir, name))
		return err == nil && info.Mode().IsRegular()
	}
	return dir, isFile("geosite.dat"), isFile("geoip.dat")
}

func (a *app) startXrayProcess(exe, home string, args ...string) (*mihomoProcess, error) {
	dir, _, _ := a.xrayAssets()
	return startCoreProcessWithEnv(exe, home, []string{"XRAY_LOCATION_ASSET=" + dir, "xray.location.asset=" + dir}, args...)
}

func selectedXrayNode(id string, nodes []xrayNode) xrayNode {
	for _, node := range nodes {
		if node.ID == id {
			return node
		}
	}
	if len(nodes) != 0 {
		return nodes[0]
	}
	return xrayNode{}
}

func (a *app) engineNeedsRestart(old, next Config) bool {
	if next.Engine != old.Engine || next.AllowLAN != old.AllowLAN || effectiveTUN(next) != effectiveTUN(old) {
		return true
	}
	switch next.Engine {
	case "mihomo", "singbox":
		prev, current := old.clashFeed(old.Engine), next.clashFeed(next.Engine)
		return prev.ID != current.ID || prev.clashVersion(old.Engine) != current.clashVersion(next.Engine) ||
			prev.UseSubscriptionDNS != current.UseSubscriptionDNS ||
			!slices.Equal(old.CustomRules, next.CustomRules) || !slices.Equal(prev.ExcludeKeywords, current.ExcludeKeywords) ||
			!slices.Equal(prev.DisabledFeedRules, current.DisabledFeedRules) ||
			!slices.Equal(old.DisabledFeedRules, next.DisabledFeedRules) ||
			next.Engine == "singbox" && (next.InterruptOnSwitch != old.InterruptOnSwitch ||
				next.InterruptOnSwitch && next.Mode != old.Mode)
	case "xray":
		if next.sourceID() != old.sourceID() || next.Mode != old.Mode || next.RuleFallback != old.RuleFallback ||
			!maps.Equal(old.XrayGroups, next.XrayGroups) ||
			!localCustomRulesEqual(old.CustomRules, next.CustomRules) || next.XrayActive != old.XrayActive ||
			!slices.Equal(old.DisabledFeedRules, next.DisabledFeedRules) ||
			a.activeRuleFeedSignature(old) != a.activeRuleFeedSignature(next) {
			return true
		}
		prev, _ := old.feed(old.sourceID())
		current, _ := next.feed(next.sourceID())
		if !slices.Equal(prev.ExcludeKeywords, current.ExcludeKeywords) {
			return true
		}
		feedsChanged := prev.Base64 != current.Base64
		if next.Mode == "rule" && (feedsChanged || next.DelayTestURL != old.DelayTestURL) {
			if feedsChanged && slices.ContainsFunc(next.CustomRules, func(rule CustomRule) bool {
				return rule.Enabled && rule.Type != "process_name" && rule.Action == "proxy" && rule.Target != ""
			}) {
				return true
			}
			for _, cfg := range []Config{old, next} {
				if proxies, _ := a.xrayPolicyGroups(cfg); len(proxies) != 0 {
					return true
				}
			}
		}
		return feedsChanged && selectedXrayNode(old.XrayActive, a.xrayNodes(old)).ID != selectedXrayNode(next.XrayActive, a.xrayNodes(next)).ID
	}
	return false
}

func (a *app) startXray(c Config) (proxyEngine, error) {
	exe, err := a.coreBinary("xray")
	if err != nil {
		return nil, err
	}
	node, policy, compiled, _ := a.xrayRuleConfig(c)
	var routing *xrayRouting
	if c.Mode == "rule" && policy.main != "" {
		routing = newXrayRouting(c, policy, compiled)
	}
	listeners, err := reserveProxyPorts(c.AllowLAN, 2, c.HTTPPort, c.SOCKSPort, 0)
	if err != nil {
		return nil, err
	}
	defer closeListeners(listeners)
	metricsAddress := listeners[2].Addr().String()
	body, err := buildXrayRuntimeJSON(c, compiled, node, metricsAddress, routing)
	if err != nil {
		return nil, err
	}
	home := filepath.Join(filepath.Dir(a.path), "runtime", "xray")
	if err := os.MkdirAll(home, 0700); err != nil {
		return nil, errors.New("无法创建 Xray 运行目录")
	}
	path := filepath.Join(home, "config.json")
	if err := writeFile(path, body); err != nil {
		return nil, errors.New("无法写入 Xray 运行配置")
	}
	closeListeners(listeners)
	process, err := a.startXrayProcess(exe, home, "run", "-config", path)
	if err != nil {
		_ = os.Remove(path)
		return nil, errors.New("无法启动 Xray，请检查内核文件与 Windows 权限")
	}
	run := &xrayRuntime{
		process: process, configPath: path, nodeName: node.Name, nodeFeed: node.Feed,
		hasPolicyGroups: len(policy.groups) != 0, routing: routing, compiled: compiled,
	}
	if err := awaitCore(context.Background(), "xray", process, func(ctx context.Context) bool {
		return listenerReady(ctx, c.HTTPPort) && listenerReady(ctx, c.SOCKSPort)
	}); err != nil {
		run.close()
		return nil, err
	}
	ctx, cancel := context.WithCancel(context.Background())
	go run.trackTraffic(ctx, "http://"+metricsAddress+"/debug/vars")
	go func() {
		<-process.done
		cancel()
		a.listenerFailed(run, "Xray 进程意外退出")
	}()
	return run, nil
}

type xrayTrafficCounters struct {
	Up   int64 `json:"uplink"`
	Down int64 `json:"downlink"`
}

func readXrayTraffic(ctx context.Context, client *http.Client, endpoint string) (xrayTrafficCounters, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return xrayTrafficCounters{}, err
	}
	res, err := client.Do(req)
	if err != nil {
		return xrayTrafficCounters{}, err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return xrayTrafficCounters{}, fmt.Errorf("Xray metrics HTTP %d", res.StatusCode)
	}
	var metrics struct {
		Stats struct {
			Inbound map[string]xrayTrafficCounters `json:"inbound"`
		} `json:"stats"`
	}
	if err := json.NewDecoder(io.LimitReader(res.Body, 64<<10)).Decode(&metrics); err != nil {
		return xrayTrafficCounters{}, err
	}
	if metrics.Stats.Inbound == nil {
		return xrayTrafficCounters{}, errors.New("Xray metrics missing inbound counters")
	}
	httpTraffic, socksTraffic := metrics.Stats.Inbound["http"], metrics.Stats.Inbound["socks"]
	totals := xrayTrafficCounters{Up: httpTraffic.Up + socksTraffic.Up, Down: httpTraffic.Down + socksTraffic.Down}
	if httpTraffic.Up < 0 || httpTraffic.Down < 0 || socksTraffic.Up < 0 || socksTraffic.Down < 0 || totals.Up < 0 || totals.Down < 0 {
		return xrayTrafficCounters{}, errors.New("Xray metrics invalid inbound counters")
	}
	return totals, nil
}

func (r *xrayRuntime) trackTraffic(ctx context.Context, endpoint string) {
	client := &http.Client{
		Transport: &http.Transport{}, Timeout: 750 * time.Millisecond,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	defer client.CloseIdleConnections()
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	var previous xrayTrafficCounters
	var previousAt time.Time
	for ctx.Err() == nil {
		current, err := readXrayTraffic(ctx, client, endpoint)
		now := time.Now()
		var rate *trafficRate
		if err != nil {
			previousAt = time.Time{}
		} else {
			r.counters.record(current.Up, current.Down, now)
			if !previousAt.IsZero() && current.Up >= previous.Up && current.Down >= previous.Down {
				seconds := now.Sub(previousAt).Seconds()
				rate = &trafficRate{
					measured: now,
					Up:       int64(float64(current.Up-previous.Up) / seconds),
					Down:     int64(float64(current.Down-previous.Down) / seconds),
				}
			}
			previous, previousAt = current, now
		}
		r.traffic.Store(rate)
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

var xrayProbeSlots = make(chan struct{}, 4)

func (a *app) testXray(ctx context.Context, id string) (probeResult, error) {
	index := a.beginXrayProbe()
	node, ok := a.xrayProbeNode(index, id)
	if !ok {
		return probeResult{}, errors.New("未找到 Xray 节点")
	}
	elapsed, err := a.measureXray(ctx, node, index.url)
	if ctx.Err() != nil {
		return probeResult{}, ctx.Err()
	}
	if a.beginXrayProbe() != index {
		return probeResult{}, errors.New("测速设置或节点来源已更改，请重新检测")
	}
	return measuredProbe(elapsed, err), nil
}

func (a *app) measureXray(ctx context.Context, node xrayNode, rawURL string) (time.Duration, error) {
	address, err := resolveDelayHost(ctx, rawURL)
	if err != nil {
		return 0, err
	}
	select {
	case xrayProbeSlots <- struct{}{}:
		defer func() { <-xrayProbeSlots }()
	case <-ctx.Done():
		return 0, ctx.Err()
	}
	exe, err := a.coreBinary("xray")
	if err != nil {
		return 0, err
	}
	home, err := os.MkdirTemp(filepath.Dir(a.path), ".xray-test-")
	if err != nil {
		return 0, errors.New("无法创建 Xray 测速目录")
	}
	defer os.RemoveAll(home)
	listeners, err := reservePorts(0, 0)
	if err != nil {
		return 0, err
	}
	defer closeListeners(listeners)
	c := defaults()
	c.Mode = "global"
	c.HTTPPort, c.SOCKSPort = listenerPort(listeners[0]), listenerPort(listeners[1])
	body, err := xrayRuntimeJSON(c, rules{}, node, "")
	if err != nil {
		return 0, err
	}
	path := filepath.Join(home, "config.json")
	if err := writeFile(path, body); err != nil {
		return 0, errors.New("无法写入 Xray 测速配置")
	}
	closeListeners(listeners)
	process, err := a.startXrayProcess(exe, home, "run", "-config", path)
	if err != nil {
		return 0, errors.New("无法启动 Xray 测速实例")
	}
	defer process.stop()
	if err := awaitCore(ctx, "xray", process, func(ctx context.Context) bool { return listenerReady(ctx, c.HTTPPort) }); err != nil {
		return 0, err
	}
	transport := &http.Transport{Proxy: http.ProxyURL(testProxyURL(c.HTTPPort))}
	defer transport.CloseIdleConnections()
	client := &http.Client{
		Transport: transport, Timeout: 5 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, effectiveDelayURL(rawURL), nil)
	if err != nil {
		return 0, errors.New("无法生成测速请求")
	}
	if address.IsValid() {
		// Send the checked IP through SOCKS while preserving the HTTP host and TLS identity.
		proxy := testProxyURL(c.SOCKSPort)
		proxy.Scheme = "socks5"
		transport.Proxy = http.ProxyURL(proxy)
		transport.TLSClientConfig = &tls.Config{ServerName: req.URL.Hostname(), MinVersion: tls.VersionTLS12}
		port := req.URL.Port()
		if port == "" {
			port = "80"
			if req.URL.Scheme == "https" {
				port = "443"
			}
		}
		req.URL.Host = net.JoinHostPort(address.String(), port)
	}
	start := time.Now()
	response, err := client.Do(req)
	if err != nil {
		return 0, coreProbeError("Xray", err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusNoContent {
		return 0, fmt.Errorf("预期 HTTP 204，实际收到 HTTP %d", response.StatusCode)
	}
	return time.Since(start), nil
}
