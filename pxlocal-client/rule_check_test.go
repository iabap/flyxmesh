package main

import (
	"encoding/json"
	"net/http"
	"slices"
	"strings"
	"testing"
)

func TestCustomRuleCheck(t *testing.T) {
	items := []CustomRule{
		{ID: "off", Type: "domain", Value: "api.cloud.test", Action: "reject"},
		{ID: "suffix", Type: "domain_suffix", Value: "Cloud.Test", Action: "proxy", Enabled: true},
		{ID: "keyword", Type: "domain_keyword", Value: "api", Action: "direct", Enabled: true},
		{ID: "numbers", Type: "domain_keyword", Value: "203", Action: "reject", Enabled: true},
		{ID: "range", Type: "ip_cidr", Value: "203.0.113.0/24", Action: "direct", Enabled: true},
		{ID: "v6", Type: "ip_cidr", Value: "2001:db8::/32", Action: "proxy", Enabled: true},
		{ID: "process", Type: "process_name", Value: "api.cloud.test", Action: "reject", Enabled: true},
	}
	a := &app{cfg: defaults()}
	a.cfg.CustomRules = items
	for _, test := range []struct {
		input, host string
		local       bool
		matches     []string
	}{
		{" API.Cloud.TEST. ", "api.cloud.test", false, []string{"off", "suffix", "keyword"}},
		{"api.test", "api.test", false, []string{"keyword"}},
		{"203.0.113.127", "203.0.113.127", false, []string{"range"}},
		{"[2001:db8::203]", "2001:db8::203", false, []string{"v6"}},
		{"fakecloud.test", "fakecloud.test", false, []string{}},
		{"router.local", "router.local", true, []string{}},
		{"127.0.0.1", "127.0.0.1", true, []string{}},
	} {
		req, _ := json.Marshal(map[string]string{"host": test.input})
		w := desktopControlRequest(a, http.MethodPost, "/api/rules/check", string(req))
		var got ruleCheckResult
		if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &got) != nil || got.Host != test.host || got.Local != test.local ||
			got.Matches == nil || !slices.Equal(got.Matches, test.matches) {
			t.Fatalf("check %q: HTTP %d, %s", test.input, w.Code, w.Body.String())
		}
	}
	for _, raw := range []string{"", "a b", "https://u:PRIVATE@example.test", "[example.test]", "cloud.test/path?token=PRIVATE", "203.0.113.0/24", "1.999.0.1", "[::1", "[[::1]]"} {
		req, _ := json.Marshal(map[string]string{"host": raw})
		w := desktopControlRequest(a, http.MethodPost, "/api/rules/check", string(req))
		if w.Code != http.StatusBadRequest || strings.Contains(w.Body.String(), "PRIVATE") {
			t.Fatal("invalid input was accepted or echoed")
		}
	}
}
