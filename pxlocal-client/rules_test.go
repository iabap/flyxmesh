package main

import (
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestOrderedCustomAndFeedRouting(t *testing.T) {
	custom := []CustomRule{
		{ID: "1", Type: "domain", Value: "https://Allow.Example.com/path", Action: "direct", Enabled: true},
		{ID: "2", Type: "domain_suffix", Value: "*.example.com", Action: "proxy", Enabled: true},
		{ID: "3", Type: "domain_keyword", Value: "ads-block", Action: "reject", Enabled: true},
		{ID: "4", Type: "domain", Value: "paused.test", Action: "proxy", Enabled: false},
		{ID: "5", Type: "ip_cidr", Value: "198.51.100.0/28", Action: "direct", Enabled: true},
		{ID: "6", Type: "ip_cidr", Value: "198.51.100.0/24", Action: "proxy", Enabled: true},
		{ID: "7", Type: "ip_cidr", Value: "203.0.113.7", Action: "proxy", Enabled: true},
	}
	feed := []compiledRule{
		{kind: "domain_suffix", value: "sub.org", action: "proxy", source: "feed"},
		{kind: "domain", value: "direct.sub.org", action: "direct", source: "feed"},
	}
	r, err := compileRules(custom, feed, "", "direct")
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		mode, host, address string
		wantAction          string
	}{
		{"rule", "allow.example.com", "", "direct"},
		{"rule", "example.com", "", "proxy"},
		{"rule", "sub.example.com", "", "proxy"},
		{"rule", "falseexample.com", "", "direct"},
		{"rule", "tracker.ads-block.net", "", "reject"},
		{"rule", "paused.test", "", "direct"},
		{"rule", "203.0.113.7", "203.0.113.7", "proxy"},
		{"rule", "198.51.100.1", "198.51.100.1", "direct"},
		{"rule", "cidr.test", "198.51.100.45", "proxy"},
		{"rule", "api.sub.org", "", "proxy"},
		{"rule", "outside.test", "", "direct"},
		{"global", "outside.test", "", "proxy"},
		{"global", "allow.example.com", "", "proxy"},
		{"global", "localhost", "", "direct"},
		{"global", "server.local", "", "direct"},
		{"global", "internal.example.com", "192.168.2.2", "direct"},
		{"global", "127.0.0.5", "127.0.0.5", "direct"},
		{"global", "169.254.10.1", "169.254.10.1", "direct"},
		{"global", "172.16.2.2", "172.16.2.2", "direct"},
		{"global", "10.5.1.1", "10.5.1.1", "direct"},
		{"global", "::1", "::1", "direct"},
		{"global", "fc00::42", "fc00::42", "direct"},
		{"global", "::ffff:10.0.0.1", "::ffff:10.0.0.1", "direct"},
		{"direct", "example.com", "", "direct"},
	} {
		var addresses []netip.Addr
		if tc.address != "" {
			addresses = append(addresses, netip.MustParseAddr(tc.address))
		}
		got := r.decision(tc.mode, canonicalHost(tc.host), addresses)
		if got.Action != tc.wantAction {
			t.Errorf("%s %s (%s) = %+v, want action %q", tc.mode, tc.host, tc.address, got, tc.wantAction)
		}
		if tc.host == "internal.example.com" && got.Private.String() != tc.address {
			t.Errorf("private DNS answer was not pinned: %v", got.Private)
		}
	}
}

func TestRuleFallbackPrecedence(t *testing.T) {
	// Follow subscription MATCH,PROXY by default when fallback is empty/auto.
	r, err := compileRules(nil, nil, "", "proxy")
	if err != nil {
		t.Fatal(err)
	}
	if d := r.decision("rule", "unlisted.example.org", nil); d.Action != "proxy" || !strings.Contains(d.Rule, "订阅兜底") {
		t.Fatalf("auto fallback from proxy feed: %+v", d)
	}
	// Explicit direct overrides feed proxy fallback.
	r, err = compileRules(nil, nil, "direct", "proxy")
	if err != nil {
		t.Fatal(err)
	}
	if d := r.decision("rule", "unlisted.example.org", nil); d.Action != "direct" {
		t.Fatalf("explicit direct fallback: %+v", d)
	}
	// Explicit proxy overrides feed direct fallback.
	r, err = compileRules(nil, nil, "proxy", "direct")
	if err != nil {
		t.Fatal(err)
	}
	if d := r.decision("rule", "unlisted.example.org", nil); d.Action != "proxy" {
		t.Fatalf("explicit proxy fallback: %+v", d)
	}
	if _, err := compileRules(nil, nil, "unsupported", ""); err == nil {
		t.Fatal("invalid fallback was accepted")
	}
}

func TestParseBatchRulesAndLegacyMigration(t *testing.T) {
	batch := `
# Clash, SwitchyOmega, plain domains and IPs
DOMAIN-SUFFIX,OpenAI.com,PROXY
DOMAIN,corp.internal,DIRECT
DOMAIN-KEYWORD,adservice,REJECT
IP-CIDR,203.0.113.7/24,DIRECT,no-resolve
*.github.com +proxy
exact.test
198.51.100.9
`
	parsed, skipped, err := parseBatchRules(batch, "proxy")
	if err != nil || skipped != 0 || len(parsed) != 7 {
		t.Fatalf("parsed %d rules (skipped %d): %v", len(parsed), skipped, err)
	}
	if parsed[0].Type != "domain_suffix" || parsed[0].Value != "openai.com" || parsed[0].Action != "proxy" ||
		parsed[1].Type != "domain" || parsed[1].Value != "corp.internal" || parsed[1].Action != "direct" ||
		parsed[2].Type != "domain_keyword" || parsed[2].Value != "adservice" || parsed[2].Action != "reject" ||
		parsed[3].Type != "ip_cidr" || parsed[3].Value != "203.0.113.0/24" || parsed[3].Action != "direct" ||
		parsed[4].Type != "domain_suffix" || parsed[4].Value != "github.com" || parsed[4].Action != "proxy" ||
		parsed[5].Type != "domain" || parsed[5].Value != "exact.test" || parsed[5].Action != "proxy" ||
		parsed[6].Type != "ip_cidr" || parsed[6].Value != "198.51.100.9/32" {
		t.Fatalf("unexpected batch parse: %+v", parsed)
	}

	// Untouched legacy hardcoded recommended rules should migrate to empty custom rules.
	dir := t.TempDir()
	path := filepath.Join(dir, "pxlocal.json")
	raw := `{"version":1,"engine":"https","mode":"rule","http_port":7890,"socks_port":7891,"rules":{"proxy_text":` +
		`"` + strings.ReplaceAll(legacyRecommendedRules, "\n", `\n`) + `","direct_text":""}}`
	if err := os.WriteFile(path, []byte(raw), 0600); err != nil {
		t.Fatal(err)
	}
	cfg, err := loadConfig(path)
	if err != nil || len(cfg.CustomRules) != 0 || cfg.RuleFallback != "" {
		t.Fatalf("untouched legacy rules should migrate cleanly to empty: %+v %v", cfg, err)
	}

	// Customized legacy rules should be preserved with direct rules before proxy rules.
	customRaw := `{"version":1,"engine":"https","mode":"rule","http_port":7890,"socks_port":7891,"rules":{"proxy_text":"*.custom.org","direct_text":"corp.internal","fallback":"proxy"}}`
	if err := os.WriteFile(path, []byte(customRaw), 0600); err != nil {
		t.Fatal(err)
	}
	cfg, err = loadConfig(path)
	if err != nil || len(cfg.CustomRules) != 2 || cfg.RuleFallback != "proxy" ||
		cfg.CustomRules[0].Value != "corp.internal" || cfg.CustomRules[0].Action != "direct" ||
		cfg.CustomRules[1].Value != "custom.org" || cfg.CustomRules[1].Action != "proxy" {
		t.Fatalf("customized legacy rules did not migrate: %+v %v", cfg, err)
	}
}
