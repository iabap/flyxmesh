package main

import (
	"encoding/binary"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
)

func TestParseClashFeedRules(t *testing.T) {
	rows := []any{
		" GEOIP,LAN,DIRECT ",
		"DOMAIN, Login.Example.com. , PROXY",
		"DOMAIN-SUFFIX, corp.internal, 全球直连",
		"DOMAIN-KEYWORD, tracker, 广告拦截",
		"IP-CIDR,192.0.2.7/24,DIRECT,no-resolve",
		"IP-CIDR6,2001:db8::7/64,外网,no-resolve",
		"RULE-SET,cn,全球直连",
		"FINAL,外网",
	}
	compiled, views, feedDefault, unsupported := parseClashFeedRules(rows)
	if feedDefault != "proxy" || unsupported != 1 || len(views) != 8 || len(compiled) != 5 {
		t.Fatalf("parsed feed rules: compiled=%d views=%d default=%q unsupported=%d", len(compiled), len(views), feedDefault, unsupported)
	}
	// GEOIP,LAN,DIRECT is covered by built-in LAN protection; RULE-SET is marked unsupported on HTTPS/Xray.
	if !views[0].Supported || views[6].Supported {
		t.Fatalf("unexpected support flags: lan=%+v ruleset=%+v", views[0], views[6])
	}
	if compiled[0].kind != "domain" || compiled[0].value != "login.example.com" || compiled[0].action != "proxy" ||
		compiled[1].kind != "domain_suffix" || compiled[1].value != "corp.internal" || compiled[1].action != "direct" ||
		compiled[2].kind != "domain_keyword" || compiled[2].value != "tracker" || compiled[2].action != "reject" {
		t.Fatalf("unexpected compiled feed rules: %+v", compiled)
	}
}

func TestRejectFallbackWithoutGroups(t *testing.T) {
	for _, kind := range []string{"MATCH", "FINAL"} {
		t.Run(kind, func(t *testing.T) {
			a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
			feed := Feed{ID: uniqueID(), Name: "Example", Kind: "flyx"}
			bodies := feedBodies{yaml: []byte("proxies: []\nrules:\n  - " + kind + ",REJECT\n"), base64: []byte(testXrayLink)}
			if err := a.saveFeed(feed, bodies, []Profile{{Name: "Upstream", Host: "proxy.example", Port: 443}}, true, false); err != nil {
				t.Fatal(err)
			}
			cfg, compiled := a.routing()
			view, err := a.feedRulesView(t.Context())
			if err != nil || view.Fallback != "reject" || view.FeedDefault != "reject" || compiled.decision("rule", "sample.example", nil).Action != "reject" {
				t.Fatalf("HTTPS decision and view: %+v %v", view, err)
			}
			cfg.Engine, cfg.Mode = "xray", "rule"
			node, _, compiled, view := a.xrayRuleConfig(cfg)
			body, err := xrayRuntimeJSON(cfg, compiled, node, "")
			runtime := decodeXrayRuntime(t, body, err)
			routes := runtime.Routing.Rules
			last := routes[len(routes)-1]
			if view.Fallback != "reject" || last.Network != "tcp,udp" || last.OutboundTag != "reject" || !strings.Contains(string(body), "blackhole") {
				t.Fatalf("Xray fallback: %+v %s", view, body)
			}
			if bin := os.Getenv("XRAY_TEST_BIN"); bin != "" {
				checkCoreConfig(t, bin, body, "run", "-test", "-config")
			}
			for _, override := range []string{"direct", "proxy"} {
				cfg.RuleFallback = override
				if got := a.compileEffectiveRules(cfg).decision("rule", "sample.example", nil).Action; got != override {
					t.Fatalf("override %q yielded %q", override, got)
				}
			}
			cfg.RuleFallback, cfg.DisabledFeedRules = "auto", []string{kind + ","}
			if got := a.compileEffectiveRules(cfg).decision("rule", "sample.example", nil).Action; got != "direct" {
				t.Fatalf("disabled fallback: %s", got)
			}
		})
	}
}

func TestImmediateFeedRulesViewAndCustomRulesAPI(t *testing.T) {
	path := filepath.Join(t.TempDir(), "pxlocal.json")
	cfg, err := loadConfig(path)
	if err != nil {
		t.Fatal(err)
	}
	a := &app{cfg: cfg, path: path}
	// Fresh install has no hardcoded rules.
	if len(a.cfg.CustomRules) != 0 {
		t.Fatalf("fresh config should not contain hardcoded rules: %+v", a.cfg.CustomRules)
	}
	// Import a Clash subscription; rules must immediately be visible and effective without manual import!
	yamlProfile := "proxies: []\nproxy-groups:\n  - name: 节点选择\n    type: select\n    proxies: [DIRECT]\nrules:\n  - GEOIP,LAN,DIRECT,no-resolve\n  - DOMAIN,corp.internal,DIRECT\n  - DOMAIN-SUFFIX,example.org,节点选择\n  - MATCH,节点选择\n"
	if err := a.action("import-mihomo", actionInput{Name: "Test Sub", Texts: []string{yamlProfile}}); err != nil {
		t.Fatal(err)
	}
	handler := a.controlHandler("127.0.0.1:7892", "test-token", func() {})
	request := func(method, path, body, token string) *httptest.ResponseRecorder {
		t.Helper()
		req := httptest.NewRequest(method, path, strings.NewReader(body))
		req.Host = "127.0.0.1:7892"
		req.Header.Set("X-PxLocal-Token", token)
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, req)
		return w
	}

	// Verify /api/rules/feed requires token and immediately shows feed rules even when stopped!
	if w := request("GET", "/api/rules/feed", "", ""); w.Code != http.StatusUnauthorized {
		t.Fatalf("unauthenticated rules/feed: %d", w.Code)
	}
	w := request("GET", "/api/rules/feed", "", "test-token")
	var view feedRulesResponse
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &view) != nil {
		t.Fatalf("rules/feed response: %d %s", w.Code, w.Body)
	}
	if view.Source != "feed" || view.FeedName != "Test Sub" || view.Fallback != "proxy" || view.Unsupported != 0 || len(view.Rules) != 4 {
		t.Fatalf("unexpected feed rules view: %+v", view)
	}

	// Verify HTTPS effective rules immediately route using the subscription rules!
	_, compiled := a.routing()
	if d := compiled.decision("rule", "corp.internal", nil); d.Action != "direct" {
		t.Fatalf("feed direct rule did not take effect: %+v", d)
	}
	if d := compiled.decision("rule", "unlisted.test", nil); d.Action != "proxy" {
		t.Fatalf("feed MATCH,节点选择 fallback did not take effect: %+v", d)
	}

	// Add a custom rule via API and verify it takes priority over subscription rules!
	customBody, _ := json.Marshal(actionInput{
		CustomRules: []CustomRule{{Type: "domain", Value: "corp.internal", Action: "proxy", Enabled: true}},
	})
	if w := request("POST", "/api/custom-rules", string(customBody), "test-token"); w.Code != http.StatusOK {
		t.Fatalf("custom-rules update failed: %d %s", w.Code, w.Body)
	}
	_, compiled = a.routing()
	if d := compiled.decision("rule", "corp.internal", nil); d.Action != "proxy" || !strings.HasPrefix(d.Rule, "自定义") {
		t.Fatalf("custom rule did not override feed rule: %+v", d)
	}

	// Batch import rules with deduplication.
	importBody, _ := json.Marshal(actionInput{
		Text:   "DOMAIN,corp.internal,DIRECT\nDOMAIN-SUFFIX,openai.com,PROXY\n*.claude.ai",
		Action: "proxy",
	})
	w = request("POST", "/api/custom-rules-import", string(importBody), "test-token")
	var importRes customRuleImportResult
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &importRes) != nil || importRes.Added != 2 || importRes.Skipped != 1 {
		t.Fatalf("custom-rules-import: %d %s", w.Code, w.Body)
	}

	// Verify Mihomo runtime YAML prepends custom rules ahead of subscription rules.
	mihomoBody, err := mihomoRuntimeYAML([]byte(yamlProfile), a.cfg, "127.0.0.1:9090", "secret")
	if err != nil {
		t.Fatal(err)
	}
	text := string(mihomoBody)
	customIdx := strings.Index(text, "DOMAIN,corp.internal,节点选择")
	feedIdx := strings.Index(text, "DOMAIN,corp.internal,DIRECT")
	if customIdx < 0 || feedIdx < 0 || customIdx > feedIdx {
		t.Fatalf("custom rules were not prepended in Mihomo YAML:\n%s", text)
	}

	// Verify sing-box runtime JSON prepends custom rules with clash_mode=rule.
	singBody, err := singboxRuntimeJSON([]byte(testSingboxProfile), a.cfg, "127.0.0.1:9090", "secret")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(singBody), `"domain_suffix": [`) || !strings.Contains(string(singBody), `"openai.com"`) {
		t.Fatalf("custom rules were not prepended in sing-box JSON:\n%s", string(singBody))
	}
}

func testGeoField(field byte, data []byte) []byte {
	return append(binary.AppendUvarint([]byte{field<<3 | 2}, uint64(len(data))), data...)
}

func testGeoEntry(code string, item []byte) []byte {
	return testGeoField(1, append(testGeoField(1, []byte(code)), testGeoField(2, item)...))
}

func TestXrayGeoRulesAndMissingAssets(t *testing.T) {
	const profile = `
proxies: []
proxy-groups:
  - {name: PROXY, type: select, proxies: [West, East]}
  - {name: AI, type: select, proxies: [PROXY]}
rules:
  - RULE-SET,site-openai,AI
  - GEOSITE,OPENAI,DIRECT
  - GEOIP,CN,DIRECT,no-resolve
  - RULE-SET,lancidr,DIRECT
  - RULE-SET,unknown,PROXY
  - GEOSITE,openai@fictional,PROXY
  - GEOIP,ZZ,PROXY
  - GEOIP,../../custom,PROXY
  - GEOIP,LAN,DIRECT
  - MATCH,PROXY
`
	a := xrayGroupFixture(t, profile)
	dir, _, _ := a.xrayAssets()
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	geosite := filepath.Join(dir, "geosite.dat")
	geoip := filepath.Join(dir, "geoip.dat")
	site := testGeoEntry("OPENAI", append([]byte{8, 2}, testGeoField(2, []byte("openai.com"))...))
	cn := testGeoEntry("CN", append(testGeoField(1, []byte{203, 0, 113, 0}), 16, 24))
	private := testGeoEntry("PRIVATE", append(testGeoField(1, []byte{10, 0, 0, 0}), 16, 8))
	for _, tc := range []struct {
		name     string
		site, ip bool
	}{
		{"both", true, true},
		{"only site", true, false},
		{"only ip", false, true},
		{"missing", false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			for _, asset := range []struct {
				path string
				have bool
				body []byte
			}{{geosite, tc.site, site}, {geoip, tc.ip, append(slices.Clone(cn), private...)}} {
				if asset.have {
					if err := os.WriteFile(asset.path, asset.body, 0600); err != nil {
						t.Fatal(err)
					}
				} else if err := os.Remove(asset.path); err != nil && !os.IsNotExist(err) {
					t.Fatal(err)
				}
			}
			node, policy, compiled, _ := a.xrayRuleConfig(a.cfg)
			routing := newXrayRouting(a.cfg, policy, compiled)
			body, err := buildXrayRuntimeJSON(a.cfg, compiled, node, "", routing)
			config := decodeXrayRuntime(t, body, err)
			var actual []string
			for _, rule := range config.Routing.Rules {
				for _, value := range append(slices.Clone(rule.Domain), rule.IP...) {
					if strings.HasPrefix(value, "geosite:") || strings.HasPrefix(value, "geoip:") {
						actual = append(actual, value)
					}
				}
			}
			var expected []string
			if tc.site {
				expected = append(expected, "geosite:openai")
			}
			if tc.ip {
				expected = append(expected, "geoip:cn", "geoip:private")
			}
			if !slices.Equal(actual, expected) {
				t.Fatalf("asset rules %v, want %v", actual, expected)
			}
			view, err := a.feedRulesView(t.Context())
			wantFlags := []bool{tc.site, tc.site, tc.ip, tc.ip, false, false, false, false, true, true}
			if err != nil || len(view.Rules) != len(wantFlags) {
				t.Fatalf("rules view: %+v %v", view, err)
			}
			wantUnsupported := 0
			for i, want := range wantFlags {
				if !want {
					wantUnsupported++
				}
				if view.Rules[i].Supported != want {
					t.Errorf("rule %+v, want supported=%v", view.Rules[i], want)
				}
			}
			if view.Unsupported != wantUnsupported {
				t.Errorf("unsupported = %d, want %d", view.Unsupported, wantUnsupported)
			}
			if tc.site {
				got := routing.siteRoute(a.cfg, "api.openai.com", nil)
				if strings.Join(got.Chain, " → ") != "AI → PROXY → West" {
					t.Errorf("geosite attribution: %+v", got)
				}
			}
			if tc.ip {
				addr := netip.MustParseAddr("203.0.113.20")
				if got := routing.siteRoute(a.cfg, addr.String(), []netip.Addr{addr}); got.ExitNode != "DIRECT" {
					t.Errorf("geoip attribution: %+v", got)
				}
			}
		})
	}
}

func TestXrayRuleSetWhitelist(t *testing.T) {
	for _, tc := range []struct{ aliases, key, value string }{
		{"site-private private", "domain", "geosite:private"},
		{"ip-private lancidr", "ip", "geoip:private"},
		{"site-category-ads-all reject ads", "domain", "geosite:category-ads-all"},
		{"site-openai openai", "domain", "geosite:openai"},
		{"site-anthropic anthropic claude", "domain", "geosite:anthropic"},
		{"site-google google", "domain", "geosite:google"},
		{"site-gemini google-gemini", "domain", "geosite:google-gemini"},
		{"site-youtube youtube", "domain", "geosite:youtube"},
		{"site-netflix netflix", "domain", "geosite:netflix"},
		{"site-disney disney", "domain", "geosite:disney"},
		{"site-github github", "domain", "geosite:github"},
		{"site-telegram telegram", "domain", "geosite:telegram"},
		{"ip-telegram telegramcidr", "ip", "geoip:telegram"},
		{"site-apple apple", "domain", "geosite:apple"},
		{"site-microsoft microsoft", "domain", "geosite:microsoft"},
		{"site-cn cn china", "domain", "geosite:cn"},
		{"ip-cn cncidr", "ip", "geoip:cn"},
		{"site-geolocation-!cn gfw proxy", "domain", "geosite:geolocation-!cn"},
		{"site-steam steam", "domain", "geosite:steam"},
		{"site-twitter twitter", "domain", "geosite:twitter"},
		{"site-discord discord", "domain", "geosite:discord"},
	} {
		for _, alias := range strings.Fields(tc.aliases) {
			key, val, ok := clashRuleSetToXray(alias, true, true)
			if !ok || key != tc.key || val != tc.value {
				t.Errorf("%s: got %q %q %t, want %q %q true", alias, key, val, ok, tc.key, tc.value)
			}
			if _, _, ok := clashRuleSetToXray(alias, key != "domain", key != "ip"); ok {
				t.Errorf("%s mapped without its required asset", alias)
			}
		}
	}
	for _, unknown := range []string{"site-unlisted", "geoip:cn", "geoip:!cn", "openai@ads", "../google", "https://example.test/cn"} {
		if _, _, ok := clashRuleSetToXray(unknown, true, true); ok {
			t.Errorf("mapped unknown rule set %s", unknown)
		}
	}
}

func TestXrayBundledAssetsAndConfig(t *testing.T) {
	binary, assets := os.Getenv("XRAY_TEST_BIN"), os.Getenv("XRAY_TEST_ASSETS")
	if binary == "" || assets == "" {
		t.Skip("set XRAY_TEST_BIN and XRAY_TEST_ASSETS for bundled core validation")
	}
	var profile strings.Builder
	profile.WriteString("proxies: []\nproxy-groups:\n  - {name: PROXY, type: select, proxies: [West, East]}\n  - {name: Auto, type: url-test, proxies: [PROXY, West, East]}\nrules:\n")
	for alias := range xrayRuleSetAliases {
		profile.WriteString("  - RULE-SET," + alias + ",Auto\n")
	}
	profile.WriteString("  - GEOIP,IR,Auto\n  - GEOIP,RU,Auto\n  - GEOIP,ZZ,Auto\n  - MATCH,Auto\n")
	a := xrayGroupFixture(t, profile.String())
	a.cfg.CustomRules = []CustomRule{{Type: "domain", Value: "reload.test", Action: "proxy", Enabled: true}}
	dir, _, _ := a.xrayAssets()
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	for _, asset := range []string{"geosite.dat", "geoip.dat"} {
		body, err := os.ReadFile(filepath.Join(assets, asset))
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, asset), body, 0600); err != nil {
			t.Fatal(err)
		}
	}
	node, policy, compiled, view := a.xrayRuleConfig(a.cfg)
	if view.Unsupported != 1 {
		t.Fatalf("bundled asset rules: %+v", view)
	}
	body, err := buildXrayRuntimeJSON(a.cfg, compiled, node, "", newXrayRouting(a.cfg, policy, compiled))
	config := decodeXrayRuntime(t, body, err)
	expected := map[string]bool{"geoip:ir": true, "geoip:ru": true}
	for _, mapped := range xrayRuleSetAliases {
		expected[mapped] = true
	}
	for _, rule := range config.Routing.Rules[3 : len(config.Routing.Rules)-1] {
		values := append(rule.Domain, rule.IP...)
		if len(values) != 1 || !expected[values[0]] || len(config.Routing.Balancers) != 1 ||
			rule.BalancerTag != config.Routing.Balancers[0].Tag || rule.OutboundTag != "" {
			t.Fatalf("unexpected geo rule: %+v", rule)
		}
		delete(expected, values[0])
	}
	if len(expected) != 0 {
		t.Fatalf("missing bundled geo rules: %v", expected)
	}
	working := t.TempDir()
	path := filepath.Join(working, "config.json")
	if err := os.WriteFile(path, body, 0600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.CommandContext(t.Context(), binary, "run", "-test", "-config", path)
	cmd.Dir = working
	cmd.Env = append(cmd.Environ(), "XRAY_LOCATION_ASSET="+dir, "xray.location.asset="+dir, "XRAY_JSON_STRICT=true")
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("bundled Xray rejected config: %v\n%s", err, output)
	}
	name := coreBinaryName("xray")
	if runtime.GOOS == "windows" {
		name += ".exe"
	}
	binaryData, err := os.ReadFile(binary)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, name), binaryData, 0700); err != nil {
		t.Fatal(err)
	}
	listeners, err := reservePorts(0, 0)
	if err != nil {
		t.Fatal(err)
	}
	a.cfg.HTTPPort, a.cfg.SOCKSPort = listenerPort(listeners[0]), listenerPort(listeners[1])
	closeListeners(listeners)
	t.Setenv("XRAY_LOCATION_ASSET", working)
	t.Setenv("xray.location.asset", working)
	if err := a.setRunning(true); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = a.setRunning(false) })
	a.mu.Lock()
	before := a.run.(*xrayRuntime)
	a.mu.Unlock()
	if err := a.action("xray-group-select", actionInput{Group: "PROXY", Name: "East"}); err != nil {
		t.Fatal(err)
	}
	a.mu.Lock()
	after := a.run.(*xrayRuntime)
	a.mu.Unlock()
	if after == before {
		t.Fatal("changing a selection did not reload the Xray process")
	}
	cfg, _ := a.routing()
	if got := after.routing.siteRoute(cfg, "reload.test", nil); got.ExitNode != "East" {
		t.Fatalf("reloaded Xray attribution: %+v", got)
	}
}
