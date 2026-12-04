package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestExtractClashRules(t *testing.T) {
	rows := []any{
		" GEOIP,LAN,DIRECT ",
		"DOMAIN, Login.Example.com. , PROXY",
		"DOMAIN-SUFFIX, corp.internal, 直连",
		"IP-CIDR,192.0.2.7/24,DIRECT,no-resolve",
		"IP-CIDR6,2001:db8::7/64,外网,no-resolve",
		"DOMAIN,example.com,REJECT-DROP",
		"DOMAIN,login.example.com,DIRECT",
		"DOMAIN-SUFFIX,EXAMPLE.COM,PROXY",
		"IP-CIDR6,192.0.2.7/24,PROXY",
		"IP-CIDR,2001:db8::/64,PROXY",
		"DOMAIN,https://example.com,PROXY",
		"DOMAIN,192.0.2.7,PROXY",
		"DOMAIN,ignored.example.com,",
		"DOMAIN-KEYWORD,example,PROXY",
		"PROCESS-NAME,example,PROXY",
		"RULE-SET,example,PROXY",
		42,
		"MATCH,",
		"FINAL,外网",
		"MATCH,DIRECT",
		"DOMAIN,after.example.com,PROXY",
	}
	want := RuleText{
		Proxy:    "login.example.com\n2001:db8::/64\n*.example.com",
		Direct:   "*.corp.internal\n192.0.2.0/24",
		Fallback: "proxy",
	}
	got, result, err := extractClashRules(rows)
	if err != nil || got != want || result != (feedRuleImport{Proxy: 3, Direct: 2, Skipped: 15, Fallback: "proxy"}) {
		t.Fatalf("extracted %+v, result %+v, error %v", got, result, err)
	}
	if _, err := compileRules(got); err != nil {
		t.Fatal(err)
	}
	for _, target := range []string{"direct", "直连", "REJECT", "Reject-Drop", "拒绝"} {
		got, result, err := extractClashRules([]any{"MATCH," + target})
		if err != nil || got != (RuleText{Fallback: "direct"}) || result != (feedRuleImport{Fallback: "direct"}) {
			t.Errorf("terminal %q: %+v %+v %v", target, got, result, err)
		}
	}
	got, result, err = extractClashRules([]any{"DOMAIN,example.com,Proxy group"})
	if err != nil || got != (RuleText{Proxy: "example.com", Fallback: "direct"}) || result.Proxy != 1 {
		t.Errorf("rules without a terminal match: %+v %+v %v", got, result, err)
	}
}

func TestImportFeedRulesAPI(t *testing.T) {
	path := filepath.Join(t.TempDir(), "pxlocal.json")
	cfg, err := loadConfig(path)
	if err != nil {
		t.Fatal(err)
	}
	a := &app{cfg: cfg, path: path}
	for _, profile := range []struct{ name, yaml string }{
		{"Mixed", "rules:\n  - GEOIP,LAN,DIRECT\n  - DOMAIN,corp.internal,DIRECT\n  - MATCH,PROXY"},
		{"Unsupported", "rules:\n  - RULE-SET,example,PROXY"},
		{"Empty", "proxies: []"},
	} {
		if err := a.action("import-mihomo", actionInput{Name: profile.name, Texts: []string{profile.yaml}}); err != nil {
			t.Fatal(err)
		}
	}
	cfg, _ = a.routing()
	mixed, unsupported, empty := cfg.Feeds[0].ID, cfg.Feeds[1].ID, cfg.Feeds[2].ID
	handler := a.controlHandler("127.0.0.1:7892", "test-token", func() {})
	request := func(method, path, body, token string) *httptest.ResponseRecorder {
		t.Helper()
		req := httptest.NewRequest(method, path, strings.NewReader(body))
		req.Host = "127.0.0.1:7892"
		req.Header.Set("X-PxLocal-Token", token)
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, req)
		return response
	}
	state := request("GET", "/api/state", "", "test-token")
	var value struct {
		RuleFeeds []string `json:"rule_feeds"`
	}
	if err := json.Unmarshal(state.Body.Bytes(), &value); err != nil || !slices.Equal(value.RuleFeeds, []string{mixed, unsupported}) {
		t.Fatalf("rule feeds: %+v %v", value, err)
	}
	importRules := func(id, token string) *httptest.ResponseRecorder {
		t.Helper()
		body, _ := json.Marshal(actionInput{ID: id})
		return request("POST", "/api/import-feed-rules", string(body), token)
	}
	if response := importRules(mixed, ""); response.Code != http.StatusUnauthorized {
		t.Fatalf("unauthenticated import: %d", response.Code)
	}
	for _, id := range []string{unsupported, empty, "missing", "../example"} {
		if response := importRules(id, "test-token"); response.Code != http.StatusBadRequest {
			t.Fatalf("failed import: %d %s", response.Code, response.Body)
		}
		current, _ := a.routing()
		if current.Rules != cfg.Rules {
			t.Fatal("failed import changed the rules")
		}
	}
	response := importRules(mixed, "test-token")
	var result feedRuleImport
	if err := json.Unmarshal(response.Body.Bytes(), &result); response.Code != http.StatusOK || err != nil ||
		result != (feedRuleImport{Direct: 1, Skipped: 1, Fallback: "proxy"}) {
		t.Fatalf("import response: %d %s", response.Code, response.Body)
	}
	current, compiled := a.routing()
	stored, err := loadConfig(path)
	want := RuleText{Direct: "corp.internal", Fallback: "proxy"}
	if err != nil || stored.Rules != want || current.Rules != want {
		t.Fatalf("stored %+v, active %+v: %v", stored.Rules, current.Rules, err)
	}
	if proxy, _ := compiled.decision("rule", "corp.internal", nil); proxy {
		t.Fatal("imported direct rule did not take effect")
	}
	if proxy, _ := compiled.decision("rule", "example.com", nil); !proxy {
		t.Fatal("imported proxy fallback did not take effect")
	}
}
