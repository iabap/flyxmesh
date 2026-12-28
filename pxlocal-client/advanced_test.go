package main

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
)

func TestProcessRuleValidationAndRuntimeConfigs(t *testing.T) {
	rule := CustomRule{Type: "process-name", Value: " WeChat.exe ", Action: "reject", Enabled: true}
	if err := rule.normalize(); err != nil || rule.Type != "process_name" || rule.Value != "WeChat.exe" ||
		normalizeRuleType("process") != "process_name" {
		t.Fatalf("process rule normalization: %+v, %v", rule, err)
	}
	for _, invalid := range []string{" ", ".", "..", "C:app.exe", `C:\Users\app.exe`, "/usr/bin/code", "bad,app", "bad\x00app", "ok\n", strings.Repeat("界", 129)} {
		bad := rule
		bad.Value = invalid
		if err := bad.normalize(); err == nil {
			t.Errorf("accepted process name %q", invalid)
		}
	}
	cfg := defaults()
	cfg.CustomRules = []CustomRule{rule}
	compiled, err := compileRules(cfg.CustomRules, nil, "", "")
	if err != nil || len(compiled.custom) != 0 {
		t.Fatalf("local process rule compilation: %+v, %v", compiled.custom, err)
	}
	if routes, reject := xrayOrderedRules([]compiledRule{{kind: "process_name", value: rule.Value, action: rule.Action}}); len(routes) > 0 || reject {
		t.Fatalf("unexpected Xray routes for process rule: %v", routes)
	}
	cfg.Engine = "xray"
	without := cfg
	without.CustomRules = nil
	if (&app{}).engineNeedsRestart(without, cfg) {
		t.Fatal("a process rule must not restart Xray")
	}
	for _, tc := range []struct{ input, mode string }{{"", "strict"}, {"find-process-mode: off\n", "off"}} {
		body, err := mihomoRuntimeYAML([]byte(tc.input+"proxies: []\nrules: ['MATCH,DIRECT']\n"), cfg, "localhost", "secret")
		if err != nil {
			t.Fatal(err)
		}
		generated, err := readMihomoYAML(body)
		if err != nil || generated["find-process-mode"] != tc.mode {
			t.Fatalf("Mihomo process mode: %s, %v", body, err)
		}
		if rules, _ := generated["rules"].([]any); len(rules) != 2 || rules[0] != "PROCESS-NAME,WeChat.exe,REJECT" {
			t.Fatalf("unexpected Mihomo process rules: %v", rules)
		}
	}
	generated := singboxCustomRules(cfg.CustomRules, "proxy", "direct")
	want := []any{map[string]any{"clash_mode": "rule", "process_name": []string{"WeChat.exe"}, "action": "reject"}}
	if !reflect.DeepEqual(generated, want) {
		t.Fatalf("unexpected sing-box process rules: %v", generated)
	}
}

func TestDelayURLValidationAndMihomoRequest(t *testing.T) {
	cfg := defaults()
	for _, bad := range []string{"test.example.com", "file:///tmp/config", "https://user:pw@example.com", "http://127.1",
		"http://[::ffff:127.0.0.1]", "http://10.0.0.1", "https://node.local", "https://local.localhost",
		"http://example.com:", "https://localhost", "http://169.254.169.254", "http://2130706433"} {
		cfg.DelayTestURL = bad
		if err := cfg.validate(); err == nil {
			t.Errorf("accepted delay URL %q", bad)
		}
	}
	cfg.DelayTestURL = " https://TEST.EXAMPLE.COM.:443/health?ok=1#ignored "
	const normalized = "https://test.example.com:443/health?ok=1"
	if err := cfg.validate(); err != nil || cfg.DelayTestURL != normalized || effectiveDelayURL("") != defaultDelayURL {
		t.Fatalf("unexpected normalized delay URL: %q, %v", cfg.DelayTestURL, err)
	}
	previous := siteLookup
	t.Cleanup(func() { siteLookup = previous })
	siteLookup = func(_ context.Context, _, name string) ([]netip.Addr, error) {
		switch name {
		case "test.example.com.":
			return []netip.Addr{netip.MustParseAddr("8.8.8.8")}, nil
		case "blocked.example.com.":
			return nil, errors.New("lookup timeout")
		default:
			return []netip.Addr{netip.MustParseAddr("8.8.8.8"), netip.MustParseAddr("10.0.0.1")}, nil
		}
	}
	mock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/proxies/Test" {
			fmt.Fprintf(w, `{"extra":{%q:{"alive":true},"https://blocked.example.com/204":{"alive":true}}}`, normalized)
			return
		}
		if r.URL.Path != "/proxies/Test/delay" || r.URL.Query().Get("expected") != "204" ||
			(r.URL.Query().Get("url") != normalized && r.URL.Query().Get("url") != "https://blocked.example.com/204") {
			t.Errorf("unexpected controller request: %s", r.URL)
		}
		fmt.Fprint(w, `{"delay":123}`)
	}))
	defer mock.Close()
	controller := newMihomoController(mock.Listener.Addr().String(), "fixture")
	if _, err := controller.delay(t.Context(), "Test", false, cfg.DelayTestURL); err != nil {
		t.Fatal(err)
	}
	if _, err := controller.delay(t.Context(), "Test", false, "https://blocked.example.com/204"); err != nil {
		t.Fatalf("unresolved custom delay domain should proceed via proxy: %v", err)
	}
	if _, err := controller.delay(t.Context(), "Test", false, "https://private.example.com/test"); err == nil {
		t.Fatal("controller accepted a mixed public/private DNS response")
	}
}

func TestFlushDNSControl(t *testing.T) {
	for _, tc := range []struct {
		engine, name string
		dns, fake    int
		want         string
		code         int
	}{
		{"mihomo", "both", 204, 204, "DNS 和 Fake-IP", 200},
		{"mihomo", "dns only", 204, 404, "已清理 DNS 缓存", 200},
		{"mihomo", "fakeip only", 404, 204, "已清理 Fake-IP 缓存", 200},
		{"mihomo", "unavailable", 404, 404, "暂不支持", 200},
		{"mihomo", "failed", 500, 204, "HTTP 500", 400},
		{"singbox", "fakeip", 404, 204, "已清理 Fake-IP 缓存", 200},
		{"singbox", "unavailable", 404, 404, "暂不支持", 200},
		{"https", "unsupported core", 404, 404, "需要运行中的", 400},
	} {
		t.Run(tc.engine+"/"+tc.name, func(t *testing.T) {
			requests := make(chan string, 4)
			mock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method != http.MethodPost || r.Header.Get("Authorization") != "Bearer core-token" {
					t.Errorf("unexpected controller request: %s %s", r.Method, r.URL.Path)
				}
				requests <- r.URL.Path
				switch r.URL.Path {
				case "/cache/dns/flush":
					w.WriteHeader(tc.dns)
				case "/cache/fakeip/flush":
					w.WriteHeader(tc.fake)
				default:
					t.Errorf("unexpected route: %s", r.URL.Path)
					w.WriteHeader(http.StatusNotFound)
				}
			}))
			defer mock.Close()
			a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "pxlocal.json")}
			a.cfg.Engine = tc.engine
			if supportsTUN(tc.engine) {
				controller := newMihomoController(mock.Listener.Addr().String(), "core-token")
				controller.engine = engineName(tc.engine)
				a.run = &mihomoRuntime{controller: controller}
			}
			handler := a.controlHandler("localhost", "ui-token", func() {})
			request := func(token string) *httptest.ResponseRecorder {
				r := httptest.NewRequest(http.MethodPost, "/api/flush-dns", nil)
				r.Host = "localhost"
				r.Header.Set("X-PxLocal-Token", token)
				w := httptest.NewRecorder()
				handler.ServeHTTP(w, r)
				return w
			}
			if w := request(""); w.Code != http.StatusUnauthorized || len(requests) != 0 {
				t.Fatalf("unauthorized DNS flush: %d, %d requests", w.Code, len(requests))
			}
			if w := request("ui-token"); w.Code != tc.code || !strings.Contains(w.Body.String(), tc.want) {
				t.Fatalf("DNS flush: %d %s", w.Code, w.Body)
			}
			var want []string
			if tc.engine == "mihomo" {
				want = append(want, "/cache/dns/flush")
			}
			if supportsTUN(tc.engine) {
				want = append(want, "/cache/fakeip/flush")
			}
			got := make([]string, 0, len(requests))
			for len(requests) != 0 {
				got = append(got, <-requests)
			}
			if !slices.Equal(got, want) {
				t.Fatalf("controller calls: %v, want %v", got, want)
			}
		})
	}
}
