package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

func TestDomainTraceDNS(t *testing.T) {
	previous := siteLookup
	t.Cleanup(func() { siteLookup = previous })
	for _, test := range []struct {
		name, mode, status string
		ips                []string
		err                error
		wantPublic         int
	}{
		{name: "public", mode: "direct", status: "ok", wantPublic: 5,
			ips: []string{"1.1.1.1", "8.8.8.8", "8.8.4.4", "9.9.9.9", "2606:4700:4700::1111"}},
		{name: "fake-ip-proxy", mode: "rule", status: "warn", ips: []string{"198.18.0.1"}},
		{name: "private-direct", mode: "direct", status: "error", ips: []string{"10.0.0.1"}},
		{name: "mixed-direct", mode: "direct", status: "error", ips: []string{"1.1.1.1", "::1"}},
		{name: "empty-direct", mode: "direct", status: "error"},
		{name: "empty-proxy", mode: "global", status: "warn"},
		{name: "timeout", mode: "global", status: "warn", err: context.DeadlineExceeded},
	} {
		t.Run(test.name, func(t *testing.T) {
			siteLookup = func(ctx context.Context, network, name string) ([]netip.Addr, error) {
				if deadline, ok := ctx.Deadline(); !ok || time.Until(deadline) > 1500*time.Millisecond || name != "example.com." || network != "ip" {
					t.Errorf("unexpected DNS request: %s %s %v", network, name, deadline)
				}
				var addresses []netip.Addr
				for _, ip := range test.ips {
					addresses = append(addresses, netip.MustParseAddr(ip))
				}
				return addresses, test.err
			}
			dns, public := resolveDomainTrace(t.Context(), "example.com", test.mode)
			if dns.Status != test.status || len(dns.IPs) != min(4, len(test.ips)) || len(public) != test.wantPublic ||
				(dns.Warning != "") != (test.status == "warn") || (dns.Error != "") != (test.status == "error") {
				t.Fatalf("DNS = %+v, public = %v", dns, public)
			}
		})
	}
	dns, _ := resolveDomainTrace(t.Context(), "2606:4700:4700::1111", "direct")
	if dns.Status != "ok" || !slices.Equal(dns.IPs, []string{"2606:4700:4700::1111"}) {
		t.Fatalf("literal IPv6: %+v", dns)
	}
}

func TestDomainTraceRejectRouteAndValidation(t *testing.T) {
	previous := siteLookup
	siteLookup = func(context.Context, string, string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("198.18.0.5")}, nil
	}
	t.Cleanup(func() { siteLookup = previous })
	cfg := defaults()
	cfg.CustomRules = []CustomRule{{Type: "domain_suffix", Value: "example.com", Action: "reject", Enabled: true}}
	a := &app{cfg: cfg, path: filepath.Join(t.TempDir(), "config.json")}
	a.rules = a.compileEffectiveRules(cfg)
	for _, raw := range []string{"", "file:///etc/hosts", "http://localhost", "https://10.0.0.1", "https://user:pass@example.com", "bad..example"} {
		body, _ := json.Marshal(map[string]string{"target": raw})
		if w := desktopControlRequest(a, http.MethodPost, "/api/domain-trace", string(body)); w.Code != http.StatusBadRequest {
			t.Errorf("%q accepted: %d %s", raw, w.Code, w.Body)
		}
	}
	w := desktopControlRequest(a, http.MethodPost, "/api/domain-trace", `{"target":"https://ADS.EXAMPLE.COM/path#fragment"}`)
	var result domainTraceResponse
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &result) != nil || result.Domain != "ads.example.com" ||
		result.URL != "https://ads.example.com/path" || result.CheckedAt.IsZero() || result.OK ||
		result.DNS.Status != "warn" || result.Rule.Status != "reject" || result.Rule.Layer != "custom" ||
		result.Route.Status != "reject" || result.FailedStage != "rule" ||
		result.Handshake.Status != "skipped" || result.Handshake.StageDetail != "规则已拦截" {
		t.Fatalf("rejected trace: %d %+v", w.Code, result)
	}
	a.cfg.Mode = "direct"
	result, err := a.traceDomain(t.Context(), "ads.example.com")
	if err != nil || result.FailedStage != "dns" || result.DNS.Status != "error" || result.Handshake.Status != "skipped" {
		t.Fatalf("failed direct DNS: %+v %v", result, err)
	}
	chain := traceClashChain("Group", map[string]mihomoProxy{"Group": {Now: "Other"}, "Other": {Now: "Group"}})
	if chain.Status != "error" || !slices.Equal(chain.Chain, []string{"Group", "Other"}) {
		t.Fatalf("policy cycle: %+v", chain)
	}
}

func TestDomainTraceReconcilesWithLiveClashConnection(t *testing.T) {
	var sourcePort atomic.Pointer[string]
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Hostname() != "example.com" {
			t.Errorf("unexpected proxy target %s", r.URL)
		}
		_, port, _ := net.SplitHostPort(r.RemoteAddr)
		sourcePort.Store(&port)
		w.WriteHeader(http.StatusForbidden)
	}))
	defer proxy.Close()
	controller := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/rules":
			_, _ = fmt.Fprint(w, `{"rules":[{"type":"DomainSuffix","payload":"example.com","proxy":"Proxy"}]}`)
		case "/proxies":
			_, _ = fmt.Fprint(w, `{"proxies":{"Proxy":{"type":"Selector","now":"Inferred","all":["Inferred", "Policy"]},
				"Inferred":{"type":"Shadowsocks"},"Policy":{"type":"Selector","now":"Live","all":["Live"]},"Live":{"type":"VLESS"}}}`)
		case "/connections":
			if port := sourcePort.Load(); port != nil {
				_, _ = fmt.Fprintf(w, `{"connections":[{"metadata":{"host":"example.com","sourcePort":%q},"chains":["Live","Policy","Proxy"],"rule":"DomainSuffix","rulePayload":"example.com","start":%q}]}`,
					*port, time.Now().UTC().Format(time.RFC3339Nano))
			}
		default:
			http.NotFound(w, r)
		}
	}))
	defer controller.Close()
	previous := siteLookup
	t.Cleanup(func() { siteLookup = previous })
	siteLookup = func(context.Context, string, string) ([]netip.Addr, error) {
		return nil, context.DeadlineExceeded
	}
	cfg := defaults()
	cfg.Engine = "mihomo"
	cfg.HTTPPort = proxy.Listener.Addr().(*net.TCPAddr).Port
	runtime := &mihomoRuntime{controller: newMihomoController(strings.TrimPrefix(controller.URL, "http://"), "")}
	a := &app{cfg: cfg, run: runtime}
	result, err := a.traceDomain(t.Context(), "http://example.com/path")
	if err != nil || !result.OK || result.FailedStage != "" || result.Rule.Layer != "feed" || result.Rule.Target != "Proxy" ||
		result.DNS.Status != "warn" || result.Handshake.Status != "restricted" || result.Handshake.HTTPStatus != http.StatusForbidden ||
		result.Route.ExitNode != "Live" || result.Route.Protocol != "vless" ||
		!slices.Equal(result.Route.Chain, []string{"Proxy", "Policy", "Live"}) {
		t.Fatalf("live trace: %+v %v", result, err)
	}
	proxy.Close()
	result, err = a.traceDomain(t.Context(), "http://example.com/path")
	if err != nil || result.OK || result.FailedStage != "handshake" ||
		result.Handshake.Status != "error" || result.Handshake.StageDetail != "连接被拒绝" {
		t.Fatalf("failed handshake: %+v %v", result, err)
	}
}

func TestDomainTraceHandshakeErrors(t *testing.T) {
	for _, tc := range []struct {
		err  error
		want string
	}{
		{context.DeadlineExceeded, "连接超时"},
		{fmt.Errorf("dial: %w", syscall.ECONNREFUSED), "连接被拒绝"},
		{tls.RecordHeaderError{}, "TLS 握手失败"},
		{errors.New("proxyconnect tcp: bad gateway"), "代理错误"},
		{errors.New(siteNonPublicDNS), siteNonPublicDNS},
		{errors.New("EOF"), "连接失败"},
	} {
		if got := traceHandshakeError(tc.err); got != tc.want {
			t.Errorf("%v -> %q, want %q", tc.err, got, tc.want)
		}
	}
}

func TestDomainTraceSingboxShowsFilteredPolicy(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
	feed := Feed{ID: uniqueID(), Name: "Sing-box"}
	if err := a.saveFeed(feed, feedBodies{singbox: []byte(filterSingboxFixture)}, nil, false, false); err != nil {
		t.Fatal(err)
	}
	if err := a.action("feed-filter", actionInput{ID: feed.ID, Text: "Traffic quota"}); err != nil {
		t.Fatal(err)
	}
	cfg, _ := a.routing()
	cfg.Engine = "singbox"
	cfg.CustomRules = []CustomRule{{Type: "domain", Value: "example.com", Action: "proxy", Target: "Real exit", Enabled: true}}
	rule, route, _ := a.traceClashRoute(t.Context(), cfg, nil, "example.com", nil)
	if rule.Layer != "custom" || rule.Target != "Real exit" || route.Status != "ok" ||
		route.Protocol != "socks" || !slices.Equal(route.Chain, []string{"Real exit"}) {
		t.Fatalf("sing-box custom route: %+v, %+v", rule, route)
	}
	cfg.CustomRules = nil
	cfg.Mode = "global"
	rule, route, _ = a.traceClashRoute(t.Context(), cfg, nil, "example.com", nil)
	if rule.Layer != "mode" || route.Status != "ok" || route.Protocol != "direct" ||
		!slices.Equal(route.Chain, []string{"Proxy", "Traffic fallback", "DIRECT"}) {
		t.Fatalf("sing-box global route: %+v, %+v", rule, route)
	}
}
