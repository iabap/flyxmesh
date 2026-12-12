package kernel

import (
	"encoding/json"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

func TestRoutingLibrarySources(t *testing.T) {
	for _, tc := range []struct{ format, source string }{
		{"clash", "payload:\n  - +.domain.test\n  - 'a.exact.test'\n  - IP-CIDR,203.0.113.9/24,no-resolve\n  - 2001:db8::/32\n"},
		{"text", " # header\nDomain.test.\nDOMAIN-SUFFIX,domain.test\nDOMAIN,a.exact.test\n203.0.113.9/24\nIP-CIDR6,2001:db8::/32\n"},
		{"singbox", `{"version":3,"rules":[{"domain_suffix":"domain.test"},{"domain":["a.exact.test"]},{"ip_cidr":["203.0.113.0/24","2001:db8::/32"]}]}`},
	} {
		data, n, err := ParseRuleLibrary(tc.format, tc.source)
		want := "domain.test\ndomain:a.exact.test\n203.0.113.0/24\n2001:db8::/32\n"
		if err != nil || n != 4 || data != want {
			t.Fatalf("%s parse: %d %q %v", tc.format, n, data, err)
		}
	}
	for _, tc := range []struct{ format, source string }{
		{"text", "good.example\nMATCH,DIRECT"}, {"text", "DOMAIN,example.org,proxy"}, {"text", "IP-CIDR,example.com"}, {"text", "! empty"}, {"text", "https://example.com"}, {"text", "@@||allow.example^"},
		{"clash", "payload: [+.good.example]\nother: evil"}, {"clash", "payload: [+.good.example]\n---\npayload: []"}, {"clash", "payload: [ &x a.b, *x ]"},
		{"singbox", `{"version":3,"rules":[{"domain":"good.example","invert":true}]}`}, {"singbox", `{"version":3,"rules":[{"domain_keyword":["com"]}]}`}, {"singbox", `{"version":3,"rules":[{"domain_suffix":[".domain.test"]}]}`},
	} {
		if _, _, err := ParseRuleLibrary(tc.format, tc.source); err == nil {
			t.Errorf("accepted %s: %s", tc.format, tc.source)
		}
	}
}

func TestRoutingCachedRuleOrder(t *testing.T) {
	p := SubscriptionRouting{Mode: "gfw", Direct: "user.domain.test", Services: map[string]string{"github": "direct"}, GFWLibraryID: 1,
		Libraries: []RoutingLibraryRef{{2, "reject"}, {3, "direct"}}}
	if _, err := p.Preview("example.test"); err == nil {
		t.Fatal("missing GFW list silently became direct")
	}
	p.BindLibraries(map[int64]LibrarySnapshot{
		1: {"GFW", "domain.test\ngithub.com\ndomain:exact.test\n"},
		2: {"Ads", "ads.domain.test\nuser.domain.test\n203.0.113.0/24\n10.0.0.0/8\n"},
		3: {"Office", "corp.domain.test\nads.domain.test\nexample.org\n"},
	})
	for _, tc := range []struct{ host, target, source, library string }{
		{"xyz.domain.test", builderMain, "gfw", "GFW"}, {"xyz.exact.test", "DIRECT", "final", ""}, {"exact.test", builderMain, "gfw", "GFW"},
		{"corp.domain.test", "DIRECT", "library", "Office"}, {"ads.domain.test", "REJECT", "library", "Ads"}, {"user.domain.test", "DIRECT", "custom", ""},
		{"github.com", "DIRECT", "github", ""}, {"203.0.113.7", "REJECT", "library", "Ads"}, {"10.0.0.15", "DIRECT", "lan", ""},
	} {
		got, err := p.Preview(tc.host)
		if err != nil || got.Target != tc.target || got.Source != tc.source || got.Library != tc.library {
			t.Errorf("%s got %+v %v", tc.host, got, err)
		}
	}
	raw, _ := json.Marshal(p)
	if strings.Contains(string(raw), "example.org") {
		t.Fatal("snapshot leaked to subscription options")
	}
	for _, format := range []string{"clash", "stash", "singbox", "surge", "loon", FormatQX, "shadowrocket"} {
		body, _, err := Subscription(format, namedEndpoints("Edge"), SubOptions{Rules: true, Routing: &p})
		if err != nil || !strings.Contains(body, "corp.domain.test") || !strings.Contains(body, "203.0.113.0/24") {
			t.Errorf("missing snapshot in %s: %v", format, err)
		}
		if format == "clash" {
			var cfg map[string]any
			if err := yaml.Unmarshal([]byte(body), &cfg); err != nil {
				t.Error(err)
			}
		}
	}
	for _, refs := range [][]RoutingLibraryRef{{{1, "direct"}}, {{3, "auto"}}, {{2, "reject"}, {2, "direct"}}} {
		p.Libraries = refs
		if _, err := p.compile(); err == nil {
			t.Errorf("accepted invalid refs %+v", refs)
		}
	}
}
