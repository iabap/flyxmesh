package main

import (
	"net/netip"
	"strings"
	"testing"
)

func TestRoutingModes(t *testing.T) {
	r, err := compileRules(RuleText{
		Proxy:  "\ufeff[SwitchyOmega Conditions]\n@with result\n*.example.com +proxy\nexact.test\n203.0.113.7\n198.51.100.0/24\n*.home.local\n10.0.0.0/8\nblocked.example.com +direct # comment\n* +direct",
		Direct: "*.allow.example.com\n198.51.100.0/28",
	})
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		mode, host, address string
		proxy               bool
	}{
		{"rule", "example.com", "", true},
		{"rule", "SUB.EXAMPLE.COM.", "", true},
		{"rule", "falseexample.com", "", false},
		{"rule", "sub.exact.test", "", false},
		{"rule", "exact.test", "", true},
		{"rule", "203.0.113.7", "203.0.113.7", true},
		{"rule", "198.51.100.1", "198.51.100.1", false},
		{"rule", "cidr.test", "198.51.100.45", true},
		{"rule", "allow.example.com", "", false},
		{"rule", "blocked.example.com", "", false},
		{"rule", "outside.test", "", false},
		{"global", "outside.test", "", true},
		{"global", "allow.example.com", "", true},
		{"global", "localhost", "", false},
		{"global", "server.local", "", false},
		{"global", "internal.example.com", "192.168.2.2", false},
		{"global", "127.0.0.5", "127.0.0.5", false},
		{"global", "169.254.10.1", "169.254.10.1", false},
		{"global", "172.16.2.2", "172.16.2.2", false},
		{"global", "10.5.1.1", "10.5.1.1", false},
		{"global", "::1", "::1", false},
		{"global", "fc00::42", "fc00::42", false},
		{"global", "::ffff:10.0.0.1", "::ffff:10.0.0.1", false},
		{"direct", "example.com", "", false},
	} {
		var addresses []netip.Addr
		if tc.address != "" {
			addresses = append(addresses, netip.MustParseAddr(tc.address))
		}
		got, private := r.decision(tc.mode, canonicalHost(tc.host), addresses)
		if got != tc.proxy {
			t.Errorf("%s %s (%s) = %v, want %v", tc.mode, tc.host, tc.address, got, tc.proxy)
		}
		if tc.host == "internal.example.com" && private.String() != tc.address {
			t.Errorf("private DNS answer was not pinned: %v", private)
		}
	}
	if _, err := compileRules(RuleText{Proxy: "# valid comment\nhttps://example.com"}); err == nil || !strings.Contains(err.Error(), "第 2 行") {
		t.Fatalf("want a line-numbered validation error, got %v", err)
	}
}

func TestProxyFallback(t *testing.T) {
	source := RuleText{
		Proxy:    "*.example.com\n*.local\n10.0.0.0/8",
		Direct:   "corp.internal\nallow.example.com\n192.0.2.0/24",
		Fallback: "proxy",
	}
	r, err := compileRules(source)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		host, addr string
		proxy      bool
	}{
		{"unlisted.example.org", "", true},
		{"api.example.com", "", true},
		{"allow.example.com", "", false},
		{"corp.internal", "", false},
		{"nas.local", "", false},
		{"printer.localhost", "", false},
		{"10.0.0.8", "10.0.0.8", false},
		{"corp.example.com", "fd00::1", false},
		{"192.0.2.9", "192.0.2.9", false},
		{"198.51.100.9", "198.51.100.9", true},
	} {
		var addresses []netip.Addr
		if tc.addr != "" {
			addresses = []netip.Addr{netip.MustParseAddr(tc.addr)}
		}
		if got, private := r.decision("rule", tc.host, addresses); got != tc.proxy ||
			(tc.addr == "fd00::1" && private.String() != tc.addr) {
			t.Errorf("routing %s (%s) = %v %v, want proxy=%v", tc.host, tc.addr, got, private, tc.proxy)
		}
	}
	for _, fallback := range []string{"", "direct"} {
		source.Fallback = fallback
		r, err := compileRules(source)
		if err != nil {
			t.Fatal(err)
		}
		if got, _ := r.decision("rule", "unlisted.example.org", nil); got {
			t.Errorf("fallback %q must default to direct", fallback)
		}
	}
	if _, err := compileRules(RuleText{Fallback: "unsupported"}); err == nil {
		t.Fatal("invalid fallback was accepted")
	}
}
