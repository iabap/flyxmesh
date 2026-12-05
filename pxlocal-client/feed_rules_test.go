package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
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
