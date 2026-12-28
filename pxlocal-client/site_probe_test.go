package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestClassifySiteResponse(t *testing.T) {
	for _, tt := range []struct {
		id, body, location, mitigated string
		code                          int
		state, reason                 string
	}{
		{id: "google", code: 204, state: "ok", reason: "可用"},
		{id: "google", code: 429, state: "restricted", reason: "访问受限"},
		{id: "netflix", code: 200, state: "ok", reason: "完整解锁"},
		{id: "netflix", code: 302, location: "/gb/title/81280792", state: "ok", reason: "完整解锁"},
		{id: "netflix", code: 404, state: "restricted", reason: "仅自制剧（非全解锁）"},
		{id: "netflix", code: 403, state: "restricted", reason: "地区受限"},
		{id: "netflix", code: 302, location: "/country-unavailable", state: "restricted", reason: "地区受限"},
		{id: "netflix", code: 200, body: "Not available in your country", state: "restricted", reason: "地区受限"},
		{id: "netflix", code: 302, location: "https://unrelated.test/title/81280792", state: "restricted", reason: "访问受限"},
		{id: "disney", code: 200, state: "ok", reason: "可用"},
		{id: "disney", code: 301, location: "/en-us", state: "ok", reason: "可用"},
		{id: "disney", code: 302, location: "https://www.disneyplus.com/zh-hk/home", state: "ok", reason: "可用"},
		{id: "disney", code: 302, location: "/geo-blocked", state: "restricted", reason: "地区受限"},
		{id: "disney", code: 200, body: "Unsupported region", state: "restricted", reason: "地区受限"},
		{id: "disney", code: 451, state: "restricted", reason: "地区受限"},
		{id: "openai", code: 401, state: "ok", reason: "可用（地区支持）"},
		{id: "openai", code: 403, body: "unsupported_country", state: "restricted", reason: "地区受限"},
		{id: "chatgpt", code: 403, body: "Just a moment", state: "restricted", reason: "可达（CF 质询）"},
		{id: "chatgpt", code: 403, mitigated: "challenge", state: "restricted", reason: "可达（CF 质询）"},
		{id: "chatgpt", code: 302, location: "/unsupported", state: "restricted", reason: "访问受限"},
		{id: "chatgpt", code: 301, location: "/login", state: "ok", reason: "可用"},
		{id: "gemini", code: 302, location: "https://accounts.google.com/login", state: "ok", reason: "可用"},
		{id: "gemini", code: 302, location: "/faq", state: "restricted", reason: "地区受限"},
		{id: "gemini", code: 200, body: "isn't available in your country", state: "restricted", reason: "地区受限"},
		{id: "claude", code: 302, location: "/unavailable", state: "restricted", reason: "地区受限"},
		{id: "claude", code: 451, state: "restricted", reason: "地区受限"},
		{id: "claude", code: 403, mitigated: "challenge", state: "restricted", reason: "可达（CF 质询）"},
		{id: "github", code: 302, state: "ok", reason: "可用"},
		{id: "github", code: 503, state: "error", reason: "连接异常（HTTP 503）"},
		{id: "youtube", code: 200, state: "ok", reason: "可用"},
		{id: "custom", code: 200, state: "ok", reason: "可用"},
		{id: "custom", code: 301, location: "https://www.probe.test/", state: "ok", reason: "可用"},
		{id: "custom", code: 302, location: "/home", state: "ok", reason: "可用"},
		{id: "custom", code: 302, location: "/unavailable", state: "restricted", reason: "访问受限"},
		{id: "custom", code: 302, location: "https://blocked.test/health", state: "ok", reason: "可用"},
		{id: "custom", code: 200, location: "/blocked", mitigated: "none", state: "ok", reason: "可用"},
		{id: "custom", code: 302, location: "/%62locked", state: "restricted", reason: "访问受限"},
		{id: "custom", code: 407, state: "restricted", reason: "代理要求认证"},
		{id: "chatgpt", code: 200, mitigated: "challenge", state: "restricted", reason: "可达（CF 质询）"},
		{id: "chatgpt", code: 302, location: "/unsupported%5Fcountry?token=private", state: "restricted", reason: "地区受限"},
		{id: "github", code: 503, body: "Just a moment", state: "restricted", reason: "可达（CF 质询）"},
		{id: "github", code: 503, body: "cf-mitigated", state: "error", reason: "连接异常（HTTP 503）"},
		{id: "chatgpt", code: 403, body: "Just a moment", mitigated: "challenge; region=edge", state: "restricted", reason: "可达（CF 质询）"},
		{id: "openai", code: 403, body: "unsupported_region", state: "restricted", reason: "地区受限"},
	} {
		t.Run(fmt.Sprintf("%s-%d-%s", tt.id, tt.code, tt.reason), func(t *testing.T) {
			headers := make(http.Header)
			headers.Set("Location", tt.location)
			if tt.mitigated != "" {
				headers.Set("CF-Mitigated", tt.mitigated)
			}
			state, reason := classifySiteResponse(tt.id, tt.code, headers, tt.body)
			if state != tt.state || reason != tt.reason {
				t.Fatalf("state=%q reason=%q", state, reason)
			}
		})
	}
}

func TestCustomSiteTarget(t *testing.T) {
	for _, value := range []string{
		"", "localhost", "https://localhost./", "sub.localhost", "http://127.0.0.1", "http://10.0.0.1",
		"http://169.254.169.254", "https://[::1]", "https://[::ffff:10.0.0.1]", "https://[fe80::1%25zone]",
		"http://host.local", "http://HOST.LOCAL.", "ftp://site.test", "file:///temporary",
		"https://user:placeholder@site.test", "http://0177.0.0.1", "http://0x7f000001",
		"http://0x7f.0x0.0x0.0x1", "http://[64:ff9b::a00:1]", "http://[site.test]", "http://site.test:0", "http://site.test:65536", "//site.test",
	} {
		if _, err := customSiteTarget(value); err == nil {
			t.Errorf("accepted %q", value)
		}
	}
	got, err := customSiteTarget("  HTTP://Probe.Test.:80/path?q=1#fragment  ")
	if err != nil || got.url != "http://probe.test:80/path?q=1" || got.id != "custom" {
		t.Fatalf("normalization: %#v, %v", got, err)
	}
	if _, batch, err := selectSiteTargets(siteProbeInput{Targets: []string{"bogus"}, CustomURL: "probe.test"}); err != nil || batch {
		t.Fatalf("custom selection: batch=%v, %v", batch, err)
	}
	selected, batch, err := selectSiteTargets(siteProbeInput{Targets: []string{"gemini", "google", "gemini"}})
	if err != nil || batch || len(selected) != 2 || selected[0].id != "gemini" || selected[1].id != "google" {
		t.Fatalf("selection: %#v, batch=%v, %v", selected, batch, err)
	}
}

func TestCustomProbeUnresolvedLocallyUsesProxy(t *testing.T) {
	// Simulate a domain the local resolver cannot answer (blocked or timed out).
	const host = "blocked-probe.invalid"
	lookups := map[string][]netip.Addr{"intranet-probe.test.": {netip.MustParseAddr("10.0.0.5")}}
	previous := siteLookup
	siteLookup = func(_ context.Context, _, name string) ([]netip.Addr, error) {
		if addrs, ok := lookups[name]; ok {
			return addrs, nil
		}
		return nil, &net.DNSError{Err: "no such host", Name: name, IsNotFound: true}
	}
	t.Cleanup(func() { siteLookup = previous })
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Hostname() != host {
			t.Errorf("unexpected proxied host %q", r.URL.Hostname())
		}
		w.Header().Set("Location", "http://"+host+"/home")
		w.WriteHeader(http.StatusFound)
	}))
	defer proxy.Close()
	compiled, err := compileRules(nil, nil, "proxy", "")
	if err != nil {
		t.Fatal(err)
	}
	cfg := defaults()
	cfg.Engine = "https"
	cfg.HTTPPort = proxy.Listener.Addr().(*net.TCPAddr).Port
	target, err := customSiteTarget("http://" + host)
	if err != nil {
		t.Fatal(err)
	}
	client := siteProbeClient(cfg.HTTPPort)
	defer client.CloseIdleConnections()

	cfg.Mode = "rule"
	row := siteRouting{cfg: cfg, compiled: compiled}.probe(t.Context(), client, target)
	if row.State != "ok" || row.StatusCode != http.StatusFound || row.Reason != "可用" {
		t.Fatalf("proxied custom probe: %#v", row)
	}
	cfg.Mode = "direct"
	if row := (siteRouting{cfg: cfg, compiled: compiled}).probe(t.Context(), client, target); row.Reason != siteNonPublicDNS || row.StatusCode != 0 {
		t.Fatalf("direct custom probe: %#v", row)
	}
	cfg.Mode = "rule"
	intranet, err := customSiteTarget("http://intranet-probe.test")
	if err != nil {
		t.Fatal(err)
	}
	if row := (siteRouting{cfg: cfg, compiled: compiled}).probe(t.Context(), client, intranet); row.Reason != siteNonPublicDNS || row.StatusCode != 0 {
		t.Fatalf("intranet custom probe: %#v", row)
	}
}

func TestSiteProbeThroughProxyAndClash(t *testing.T) {
	for _, engine := range []string{"mihomo", "singbox"} {
		t.Run(engine, func(t *testing.T) {
			for _, live := range []bool{true, false} {
				t.Run(fmt.Sprintf("live=%v", live), func(t *testing.T) {
					siteProbeClashFixture(t, engine, live)
				})
			}
		})
	}
}

func siteProbeClashFixture(t *testing.T, engine string, live bool) {
	t.Helper()
	const host = "probe.test"
	proxyPort := make(chan string, 1)
	unblockBody := make(chan struct{})
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !r.URL.IsAbs() || r.URL.Hostname() != host {
			t.Errorf("request did not use forward proxy: %s", r.URL)
		}
		if r.URL.Path != "/" {
			t.Error("probe followed a redirect")
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		_, port, _ := net.SplitHostPort(r.RemoteAddr)
		proxyPort <- port
		w.Header().Set("Location", "http://localhost/forbidden")
		w.WriteHeader(http.StatusFound)
		_ = http.NewResponseController(w).Flush()
		select {
		case <-unblockBody:
		case <-r.Context().Done():
		case <-time.After(2 * time.Second):
			t.Error("controller was not queried before reading the response body")
		}
		_, _ = w.Write([]byte("probe response"))
	}))
	defer proxy.Close()

	now := time.Now()
	controllerMux := http.NewServeMux()
	controllerMux.HandleFunc("/connections", func(w http.ResponseWriter, _ *http.Request) {
		if live {
			port := <-proxyPort
			_, _ = fmt.Fprintf(w, `{"connections":[
				{"id":"older","metadata":{"host":"probe.test"},"chains":["旧节点"],"start":%q},
				{"id":"correct","metadata":{"host":"PROBE.TEST","destinationPort":80,"sourcePort":%q,"network":"tcp"},"chains":["模拟节点","节点选择","站点策略"],"rule":"DomainSuffix","rulePayload":"probe.test","start":%q},
				{"id":"other","metadata":{"host":"probe.test","sourcePort":"0"},"chains":["其他连接"],"start":%q}
			]}`, now.Add(-time.Second).Format(time.RFC3339Nano), port, now.Format(time.RFC3339Nano), now.Add(time.Second).Format(time.RFC3339Nano))
		} else {
			_, _ = w.Write([]byte(`{"connections":[]}`))
		}
		close(unblockBody)
	})
	controllerMux.HandleFunc("/rules", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"rules":[{"type":"DOMAIN","payload":"other.test","proxy":"REJECT"},
			{"type":"DomainSuffix","payload":"probe.test","proxy":"站点策略"},{"type":"FINAL","proxy":"DIRECT"}]}`))
	})
	controllerMux.HandleFunc("/proxies", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"proxies":{"站点策略":{"now":"节点选择"},"节点选择":{"now":"模拟节点"},"模拟节点":{"type":"Vless"}}}`))
	})
	controller := httptest.NewServer(controllerMux)
	defer controller.Close()

	cfg := defaults()
	cfg.Engine = engine
	cfg.HTTPPort = proxy.Listener.Addr().(*net.TCPAddr).Port
	cfg.MihomoFeed, cfg.SingboxFeed = "fixture", "fixture"
	cfg.Feeds = []Feed{{ID: "fixture", Name: "模拟订阅", YAML: "fixture", Singbox: "fixture"}}
	run := &mihomoRuntime{controller: newMihomoController(controller.Listener.Addr().String(), "fixture")}
	snapshot := siteRouting{cfg: cfg, run: run}
	client := siteProbeClient(cfg.HTTPPort)
	defer client.CloseIdleConnections()
	results := []siteProbeResult{snapshot.probe(t.Context(), client, siteTarget{"google", "模拟站点", "http://" + host + "/"})}
	snapshot.fillClashRoutes(t.Context(), run.controller, results)
	row := results[0]
	wantAttribution := "inferred"
	if live {
		wantAttribution = "live"
	}
	if row.StatusCode != 302 || row.State != "restricted" || row.ExitNode != "模拟节点" ||
		row.Attribution != wantAttribution || row.Source != "模拟订阅" || row.Rule != "DomainSuffix · probe.test" ||
		!reflect.DeepEqual(row.Chain, []string{"站点策略", "节点选择", "模拟节点"}) {
		t.Fatalf("unexpected result: %#v", row)
	}
}

func TestSiteRouteFallbackAndLocal(t *testing.T) {
	clashRules := []mihomoRule{{Type: "DOMAIN-KEYWORD", Payload: "refuse", Proxy: "REJECT"}, {Type: "MATCH", Proxy: "A"}}
	proxies := map[string]mihomoProxy{"A": {Now: "B"}, "B": {Now: "A"}, "GLOBAL": {Now: "DIRECT"}}
	if got := resolveClashSiteRoute("rule", "refuse.test", "", clashRules, proxies); got.Mode != "reject" || got.ExitNode != "REJECT" {
		t.Fatalf("reject route: %#v", got)
	}
	if got := resolveClashSiteRoute("rule", "any.test", "", clashRules, proxies); got.ExitNode != "" || len(got.Chain) != 2 {
		t.Fatalf("cyclic route: %#v", got)
	}
	if got := resolveClashSiteRoute("global", "any.test", "", clashRules, proxies); got.Mode != "direct" || got.ExitNode != "DIRECT" {
		t.Fatalf("global route: %#v", got)
	}

	compiled, err := compileRules([]CustomRule{
		{Type: "domain", Value: "direct.proxy.test", Action: "direct", Enabled: true},
		{Type: "domain", Value: "rejected.proxy.test", Action: "reject", Enabled: true},
		{Type: "domain_suffix", Value: "proxy.test", Action: "proxy", Enabled: true},
	}, nil, "proxy", "")
	if err != nil {
		t.Fatal(err)
	}
	for _, engine := range []string{"https", "xray"} {
		t.Run(engine, func(t *testing.T) {
			cfg := defaults()
			cfg.Engine = engine
			cfg.Active = "profile"
			cfg.Profiles = []Profile{{ID: "profile", Name: "HTTPS 节点"}}
			cfg.Feeds = []Feed{{ID: "feed", Name: "模拟订阅"}}
			snapshot := siteRouting{cfg: cfg, compiled: compiled, run: &xrayRuntime{nodeName: "Xray 节点", nodeFeed: "feed"}}
			node, source := snapshot.localExit()
			wantNode, wantSource := "HTTPS 节点", "手动节点"
			if engine == "xray" {
				wantNode, wantSource = "Xray 节点", "模拟订阅"
			}
			for _, tt := range []struct{ mode, host, rule, exit string }{
				{"rule", "proxy.test", "自定义 · DOMAIN-SUFFIX · proxy.test", wantNode},
				{"rule", "direct.proxy.test", "自定义 · DOMAIN · direct.proxy.test", "DIRECT"},
				{"rule", "rejected.proxy.test", "自定义 · DOMAIN · rejected.proxy.test", "REJECT"},
				{"rule", "other.test", "未命中默认代理", wantNode},
				{"global", "other.test", "全局代理", wantNode},
				{"global", "host.local", "局域网保护", "DIRECT"},
				{"direct", "proxy.test", "全局直连", "DIRECT"},
			} {
				cfg.Mode = tt.mode
				route := localSiteRoute(compiled.decision(cfg.Mode, tt.host, nil), node, source)
				if route.Rule != tt.rule || route.ExitNode != tt.exit || (tt.exit == wantNode && route.Source != wantSource) {
					t.Errorf("%s %s: %#v", tt.mode, tt.host, route)
				}
			}
		})
	}
}

func TestSiteControlTokenAndDiagnostics(t *testing.T) {
	a := &app{cfg: defaults()}
	const controlHost, token = "127.0.0.1:7892", "fixture-token"
	const privateTarget = "hidden-probe.test"
	a.logs.addEntry(logEntry{
		At: time.Now(), Level: "PROXY", Target: privateTarget, Message: "已通过上游连接",
		route: siteRoute{Mode: "proxy", ExitNode: "仅当前记录可见", Chain: []string{"仅当前记录可见"}},
	})
	handler := a.controlHandler(controlHost, token, func() {})
	request := func(method, path, body string, authenticated bool) *httptest.ResponseRecorder {
		t.Helper()
		r := httptest.NewRequest(method, path, strings.NewReader(body))
		r.Host = controlHost
		if authenticated {
			r.Header.Set("X-PxLocal-Token", token)
		}
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		return w
	}
	if code := request("POST", "/api/site-probe", "{}", false).Code; code != http.StatusUnauthorized {
		t.Errorf("unauthorized probe: %d", code)
	}
	if code := request("GET", "/api/connections", "", false).Code; code != http.StatusUnauthorized {
		t.Errorf("unauthorized connections: %d", code)
	}
	if w := request("POST", "/api/site-probe", `{"custom_url":"`+privateTarget+`"}`, true); w.Code != http.StatusBadRequest ||
		!strings.Contains(w.Body.String(), errSiteProxyStopped.Error()) {
		t.Errorf("stopped probe: %d %q", w.Code, w.Body)
	}
	w := request("GET", "/api/connections", "", true)
	var tracking siteConnectionsResponse
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &tracking) != nil || tracking.Supported ||
		len(tracking.Recent) != 1 || tracking.Recent[0].Host != privateTarget || tracking.Recent[0].ExitNode != "仅当前记录可见" {
		t.Fatalf("recent connections: %d %q", w.Code, w.Body)
	}
	a.cfg.Mode = "global"
	if _, err := a.dial(t.Context(), "203.0.113.42:443", &proxyTraffic{}); err == nil {
		t.Fatal("proxy with no node unexpectedly connected")
	}
	w = request("GET", "/api/connections", "", true)
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &tracking) != nil ||
		len(tracking.Recent) != 2 || tracking.Recent[0].Error != "请选择上游节点" || tracking.Recent[1].Error != "" ||
		tracking.Recent[0].Host != "203.0.113.42" || tracking.Recent[0].DestinationPort != "443" || tracking.Recent[0].Network != "tcp" ||
		tracking.Recent[1].DestinationPort != "" || tracking.Recent[1].Network != "" {
		t.Fatalf("recent connection failure: %d %q", w.Code, w.Body)
	}
	w = request("GET", "/api/logs", "", true)
	var logs []map[string]any
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &logs) != nil || len(logs) < 2 {
		t.Fatalf("logs: %d %q", w.Code, w.Body)
	}
	latest := logs[len(logs)-1]
	if len(latest) != 4 || latest["target"] != "203.0.113.42" || latest["message"] != "请选择上游节点" {
		t.Fatalf("connection metadata leaked into logs: %d %q", w.Code, w.Body)
	}
	w = request("GET", "/api/diagnostics", "", true)
	if w.Code != http.StatusOK || strings.Contains(w.Body.String(), privateTarget) || strings.Contains(w.Body.String(), "仅当前记录可见") {
		t.Fatalf("diagnostics: %d %q", w.Code, w.Body)
	}
}

func TestSiteRoutingCancellation(t *testing.T) {
	a := &app{cfg: defaults(), run: &proxyRuntime{}}
	_, ctx, done := a.siteSnapshot(t.Context())
	defer done()
	a.beginSiteRouteChange()
	defer a.endSiteRouteChange()
	wait, stop := context.WithTimeout(t.Context(), time.Second)
	defer stop()
	select {
	case <-ctx.Done():
	case <-wait.Done():
		t.Fatal("site request survived the route change")
	}
	if snapshot, _, finish := a.siteSnapshot(t.Context()); snapshot.active {
		finish()
		t.Fatal("probe started during a route change")
	}
}

func TestSiteConnectionsNewestFirst(t *testing.T) {
	controller := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/connections" {
			http.NotFound(w, r)
			return
		}
		now := time.Now()
		connections := make([]mihomoConnection, 102)
		for i := range connections {
			c := &connections[i]
			c.ID = fmt.Sprint(i)
			c.Start = now.Add(time.Duration(i) * time.Second)
			c.Metadata.Host = "live-probe.test"
			c.Metadata.Network = "tcp"
			c.Metadata.Process = "chrome.exe"
			c.Metadata.ProcessPath = `C:\Users\private-user\cursor.exe`
			c.Metadata.DestinationPort = json.RawMessage(`"443"`)
			c.Chains = []string{"模拟出口", "模拟规则组"}
			c.Rule, c.RulePayload = "Domain", "live-probe.test"
			c.Upload, c.Download = 2, 4
		}
		latest := &connections[len(connections)-1]
		latest.Metadata.Process = ""
		latest.Rule, latest.RulePayload = "ProcessPath", latest.Metadata.ProcessPath
		sendJSON(w, map[string]any{"connections": connections})
	}))
	defer controller.Close()
	cfg := defaults()
	cfg.Engine = "mihomo"
	a := &app{cfg: cfg, run: &mihomoRuntime{controller: newMihomoController(controller.Listener.Addr().String(), "fixture")}}
	t.Cleanup(func() {
		a.mu.Lock()
		defer a.mu.Unlock()
		a.cancelSiteRequestsLocked()
	})
	const host, token = "127.0.0.1:7892", "fixture-token"
	handler := a.controlHandler(host, token, func() {})
	req := httptest.NewRequest(http.MethodGet, "/api/connections", nil)
	req.Host = host
	req.Header.Set("X-PxLocal-Token", token)
	w := httptest.NewRecorder()
	handler.ServeHTTP(w, req)
	var result siteConnectionsResponse
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &result) != nil {
		t.Fatalf("connections: %d %q", w.Code, w.Body)
	}
	if !result.Supported || !result.Running || len(result.Connections) != 100 ||
		result.Connections[0].ID != "101" || result.Connections[99].ID != "2" {
		t.Fatalf("unexpected connection ordering or limit: %d", len(result.Connections))
	}
	got := result.Connections[0]
	if got.Host != "live-probe.test" || got.DestinationPort != "443" || got.Network != "tcp" ||
		got.Upload != 2 || got.Download != 4 || got.ExitNode != "模拟出口" ||
		got.Process != "cursor.exe" || result.Connections[1].Process != "chrome.exe" ||
		got.Rule != "ProcessPath" || strings.Contains(w.Body.String(), "private-user") ||
		!reflect.DeepEqual(got.Chain, []string{"模拟规则组", "模拟出口"}) {
		t.Fatalf("unexpected connection: %#v", got)
	}
	w = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "/api/diagnostics", nil)
	req.Host = host
	req.Header.Set("X-PxLocal-Token", token)
	handler.ServeHTTP(w, req)
	if w.Code != http.StatusOK || strings.Contains(w.Body.String(), got.Host) || strings.Contains(w.Body.String(), got.Process) {
		t.Fatalf("diagnostics: %d %q", w.Code, w.Body)
	}
}

func TestSiteProbeBatchThroughLocalProxy(t *testing.T) {
	arrived := make(chan string, len(siteTargets)+1)
	release := make(chan struct{})
	defer close(release)
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodConnect {
			t.Errorf("expected proxy CONNECT, got %s", r.Method)
		}
		arrived <- r.Host
		<-release
		w.WriteHeader(http.StatusBadGateway)
	}))
	t.Cleanup(proxy.Close)
	controller := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/rules":
			sendJSON(w, map[string]any{"rules": []mihomoRule{{Type: "MATCH", Proxy: "DIRECT"}}})
		case "/proxies":
			sendJSON(w, map[string]any{"proxies": map[string]mihomoProxy{}})
		default:
			http.NotFound(w, r)
		}
	}))
	defer controller.Close()
	cfg := defaults()
	cfg.Engine = "mihomo"
	cfg.HTTPPort = proxy.Listener.Addr().(*net.TCPAddr).Port
	a := &app{cfg: cfg, run: &mihomoRuntime{controller: newMihomoController(controller.Listener.Addr().String(), "fixture")}}

	type result struct {
		response siteProbeResponse
		err      error
	}
	completed := make(chan result, 1)
	go func() {
		response, err := a.probeSites(t.Context(), siteProbeInput{})
		completed <- result{response, err}
	}()
	for range siteProbeWorkers {
		select {
		case <-arrived:
		case <-time.After(2 * time.Second):
			t.Fatal("batch did not start four concurrent proxy requests")
		}
	}
	select {
	case <-arrived:
		t.Fatal("more than four simultaneous proxy requests")
	case <-time.After(40 * time.Millisecond):
	}
	for range len(siteTargets) + 1 {
		select {
		case release <- struct{}{}:
		case <-time.After(2 * time.Second):
			t.Fatal("batch did not send all proxy requests")
		}
	}
	select {
	case got := <-completed:
		if got.err != nil || got.response.Engine != "mihomo" || len(got.response.Results) != len(siteTargets) || got.response.Region != "" {
			t.Fatalf("unexpected batch result: %#v", got)
		}
		for i, row := range got.response.Results {
			if row.ID != siteTargets[i].id || row.State != "error" || row.ExitNode != "DIRECT" || row.Attribution != "inferred" {
				t.Fatalf("unexpected result %d: %#v", i, row)
			}
		}
	case <-time.After(2 * time.Second):
		t.Fatal("batch did not finish")
	}
}

func TestProbeSiteExit(t *testing.T) {
	for _, tc := range []struct {
		name, trace, detail string
		want                *siteExitInfo
	}{
		{"enriched", "loc=US\nip=203.0.113.42\n", `{"success":true,"ip":"203.0.113.42","city":"Seattle","connection":{"isp":"Example ISP","asn":64512}}`,
			&siteExitInfo{IP: "203.0.113.42", Region: "US", City: "Seattle", ISP: "Example ISP", ASN: "AS64512"}},
		{"failed enrichment", "ip=2001:db8::42\nloc=JP\n", "", &siteExitInfo{IP: "2001:db8::42", Region: "JP"}},
		{"different route", "ip=2001:db8::42\nloc=JP\n", `{"success":true,"ip":"203.0.113.42","city":"Seattle"}`, &siteExitInfo{IP: "2001:db8::42", Region: "JP"}},
		{"region only", "loc=GB\nip=invalid\n", "", &siteExitInfo{Region: "GB"}},
		{"invalid trace", "loc=???\nip=invalid\n", "", nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch r.URL.Path {
				case "/trace":
					fmt.Fprint(w, tc.trace)
				case "/detail":
					if tc.want == nil || tc.want.IP == "" {
						t.Error("requested details without a valid trace IP")
					}
					if tc.detail == "" {
						w.WriteHeader(http.StatusBadGateway)
					}
					fmt.Fprint(w, tc.detail)
				default:
					http.NotFound(w, r)
				}
			}))
			defer server.Close()
			previousTrace, previousExit := siteTraceURL, siteExitURL
			siteTraceURL, siteExitURL = server.URL+"/trace", server.URL+"/detail"
			t.Cleanup(func() { siteTraceURL, siteExitURL = previousTrace, previousExit })
			if got := probeSiteExit(t.Context(), server.Client()); !reflect.DeepEqual(got, tc.want) {
				t.Errorf("exit = %+v, want %+v", got, tc.want)
			}
		})
	}
}

func TestBuiltInProbeKeepsTargetsOutOfLogs(t *testing.T) {
	targets := siteTargets
	siteTargets = []siteTarget{{"fixture", "Fixture", "https://203.0.113.42/"}}
	t.Cleanup(func() { siteTargets = targets })
	cfg := defaults()
	cfg.Mode = "global"
	a := &app{cfg: cfg, run: &proxyRuntime{}}
	if _, err := a.probeSites(t.Context(), siteProbeInput{Targets: []string{"fixture"}}); err != nil {
		t.Fatal(err)
	}
	if got := a.logs.list(); len(got) != 0 {
		t.Fatalf("probe created log entries: %+v", got)
	}
}

func TestXrayPolicySiteAttribution(t *testing.T) {
	a := xrayGroupFixture(t, testXrayGroupsYAML)
	a.cfg.XrayGroups = map[string]string{"节点选择": "East"}
	a.cfg.CustomRules = []CustomRule{{Type: "domain", Value: "blocked.test", Action: "direct", Enabled: true}}
	_, policy, compiled, _ := a.xrayRuleConfig(a.cfg)
	routing := newXrayRouting(a.cfg, policy, compiled)
	for _, tc := range []struct {
		host, node, mode, source, attribution, chain string
	}{
		{"ai.test", "East", "proxy", "Paired feed", "local", "AI 服务 → 节点选择 → East"},
		{"blocked.test", "DIRECT", "direct", "", "local", "DIRECT"},
		{"foo.local", "DIRECT", "direct", "", "local", "DIRECT"},
		{"override.test", "REJECT", "reject", "", "local", "REJECT"},
		{"unmatched.test", "West", "proxy", "Paired feed", "inferred", "Fail → West"},
	} {
		got := routing.siteRoute(a.cfg, tc.host, nil)
		if got.ExitNode != tc.node || got.Mode != tc.mode || got.Source != tc.source ||
			got.Attribution != tc.attribution || strings.Join(got.Chain, " → ") != tc.chain {
			t.Errorf("%s: %+v", tc.host, got)
		}
	}
}
