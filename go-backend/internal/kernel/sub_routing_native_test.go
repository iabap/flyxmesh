package kernel

import (
	"encoding/json"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

func TestRoutingNativeSettings(t *testing.T) {
	p := &SubscriptionRouting{Mode: "smart", Platform: "android", TUN: "on", IPv6: "compat", LocalDNS: "tencent", LocalTransport: "dot", RemoteDNS: "cloudflare", RemoteTransport: "dot", IntranetDNS: "192.168.1.1", IntranetDomains: "office.test", ParallelDNS: true, Tailscale: true, ClashAPIPort: 9090}
	opts := SubOptions{Rules: true, Routing: p, ControllerSecret: "local-password", SingboxSnell: true}
	body := renderRouting(t, FormatSingbox, opts)
	var sg struct {
		Inbounds []struct {
			Type string
			MTU  int
		}
		DNS struct {
			Rules   []map[string]any
			Servers []map[string]any
		}
		Route struct{ Rules []map[string]any }
	}
	if err := json.Unmarshal([]byte(body), &sg); err != nil {
		t.Fatal(err)
	}
	if sg.Inbounds[0].MTU != 1400 || sg.Route.Rules[2]["preferred_by"] != tailscaleEndpoint || sg.DNS.Rules[0]["preferred_by"] != "dns-tailscale" {
		t.Fatal("platform or tailnet rules missing")
	}
	for _, s := range []string{"192.168.1.1", "dot.pub", "one.one.one.one", "127.0.0.1:9090", "local-password", "speculative", "500ms", "evaluate", "respond", "ip-cn"} {
		if !strings.Contains(body, s) {
			t.Errorf("missing %s in native profile", s)
		}
	}
	if strings.Contains(body, "auth_key") {
		t.Fatal("cannot distribute a tailnet key")
	}
	for _, tc := range []struct{ host, dns string }{{"printer.lan", "intranet"}, {"www.office.test", "intranet"}, {"www.douyin.com", "tencent"}, {"a.unknown.example", "parallel"}} {
		if result, err := p.Preview(tc.host); err != nil || result.DNS != tc.dns {
			t.Errorf("%s: %+v %v", tc.host, result, err)
		}
	}
	mh := renderRouting(t, FormatClash, opts)
	var parsed map[string]any
	if err := yaml.Unmarshal([]byte(mh), &parsed); err != nil {
		t.Fatal(err)
	}
	for _, s := range []string{"udp://192.168.1.1:53", "tls://dot.pub:853", "tls://one.one.one.one:853#节点选择", "127.0.0.1:9090", "fallback-filter", "+.office.test", "disable-ipv6=true", "mtu: 1400", "RULE-SET,ip-cn,DIRECT"} {
		if !strings.Contains(mh, s) {
			t.Errorf("missing %s in Mihomo profile", s)
		}
	}
	for _, f := range []string{FormatStash, FormatShadowrocket, FormatLoon, FormatSurge, FormatQX, FormatBase64} {
		if b := renderRouting(t, f, opts); strings.Contains(b, "local-password") || strings.Contains(b, "192.168.1.1") {
			t.Errorf("%s got native DNS or controller", f)
		}
	}
	opts.SingboxSnell = false
	old := renderRouting(t, FormatSingbox, opts)
	if strings.Contains(old, "tailscale") || strings.Contains(old, "speculative") || strings.Contains(old, "evaluate") || !strings.Contains(old, "dot.pub") {
		t.Fatal("failed to downgrade for older clients")
	}
	p.SingboxVersion = "1.14"
	if explicit := renderRouting(t, FormatSingbox, opts); !strings.Contains(explicit, "speculative") || !strings.Contains(explicit, "tailscale") {
		t.Fatal("lost explicit 1.14 target without UA")
	}
	opts.SingboxSnell = true
	p.SingboxVersion = "1.12"
	if explicit := renderRouting(t, FormatSingbox, opts); strings.Contains(explicit, "speculative") || strings.Contains(explicit, "tailscale") {
		t.Fatal("1.12 target received unsupported features")
	}
	p.SingboxVersion = ""
	opts.ControllerSecret = ""
	p.IPv6 = "ipv4"
	p.TUN = "off"
	p.InlineOnly = true
	body = renderRouting(t, FormatSingbox, opts)
	if strings.Contains(body, "tun-in") || strings.Contains(body, "evaluate") || strings.Contains(body, "external_controller") || !strings.Contains(body, "ipv4_only") {
		t.Fatal("invalid offline or IPv4-only profile")
	}
	p.IPv6 = "dual"
	p.ProxyIPv4Only = true
	if mh = renderRouting(t, FormatClash, opts); strings.Contains(mh, "disable-ipv6") || strings.Contains(mh, "fallback-filter") || !strings.Contains(mh, "ipv6: true") {
		t.Error("dual stack or offline flag ignored")
	}
}

func TestRoutingRejectsBadNativeOptions(t *testing.T) {
	for _, p := range []SubscriptionRouting{
		{Platform: "linux\nfoo"}, {TUN: "external"}, {IPv6: "invalid"}, {LocalTransport: "udp"}, {RemoteTransport: "udp"}, {SingboxVersion: "1.8"},
		{ClashAPIPort: 80}, {ClashAPIPort: 7890}, {ClashAPIPort: 2080}, {ClashAPIPort: 65536},
		{IntranetDNS: "8.8.8.8"}, {IntranetDNS: "127.0.0.1"}, {IntranetDNS: "169.254.169.254"}, {IntranetDomains: "example.test"},
		{IntranetDNS: "fc00::1", IntranetDomains: "example.com:53"},
	} {
		p.Mode = "smart"
		if _, err := p.compile(); err == nil {
			t.Errorf("accepted %+v", p)
		}
	}
}

func TestSingboxRuleDNS(t *testing.T) {
	for _, tc := range []struct {
		name     string
		routing  *SubscriptionRouting
		evaluate bool
	}{
		{"classic", nil, false},
		{"resolve", &SubscriptionRouting{Mode: "smart", ResolveCN: true, SingboxVersion: "1.14"}, true},
		{"parallel", &SubscriptionRouting{Mode: "smart", ParallelDNS: true, LocalDNS: "ali", SingboxVersion: "1.14"}, true},
		{"ipv4", &SubscriptionRouting{Mode: "smart", ResolveCN: true, IPv6: "ipv4", SingboxVersion: "1.12"}, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if tc.routing != nil {
				tc.routing.Services = map[string]string{"youtube": "proxy"}
			}
			body := renderRouting(t, FormatSingbox, SubOptions{Rules: true, RuleGroups: []string{"youtube"}, Routing: tc.routing})
			var cfg struct {
				DNS struct {
					Independent    bool `json:"independent_cache"`
					Reverse        bool `json:"reverse_mapping"`
					Servers, Rules []obj
				}
				Experimental struct {
					Cache struct{ Enabled bool } `json:"cache_file"`
				}
				Route struct{ Rules []obj }
			}
			if err := json.Unmarshal([]byte(body), &cfg); err != nil {
				t.Fatal(err)
			}
			if !cfg.Experimental.Cache.Enabled || !cfg.DNS.Independent || !cfg.DNS.Reverse {
				t.Fatal("missing DNS or persistent cache settings")
			}
			ipv4 := tc.routing != nil && tc.routing.IPv6 == "ipv4"
			var fake obj
			for _, server := range cfg.DNS.Servers {
				if server["tag"] == "dns-fakeip" {
					fake = server
				}
			}
			if fake["type"] != "fakeip" || fake["inet4_range"] != "198.18.0.0/15" || (ipv4 && fake["inet6_range"] != nil) || (!ipv4 && fake["inet6_range"] != "fc00::/18") {
				t.Fatalf("fakeip server %v", fake)
			}
			var evaluated bool
			servers := map[string][]string{}
			for i, r := range cfg.DNS.Rules {
				if r["action"] == "evaluate" {
					evaluated = true
					local := "dns-local"
					if tc.routing != nil && tc.routing.LocalDNS == "ali" {
						local = "dns-direct"
					}
					if r["server"] != local || r["timeout"] != "500ms" || len(cfg.DNS.Rules) < i+3 {
						t.Fatalf("evaluate %v", r)
					}
					response, fallback := cfg.DNS.Rules[i+1], cfg.DNS.Rules[i+2]
					if response["rule_set"] != "ip-cn" || response["match_response"] != true || response["race"] != true || response["action"] != "respond" || fallback["server"] != "dns-remote" || fallback["speculative"] != true {
						t.Fatalf("race %v %v", response, fallback)
					}
				}
				if r["server"] == "dns-fakeip" {
					types, _ := r["query_type"].([]any)
					if r["rewrite_ttl"] != float64(1) || len(types) == 0 || types[0] != "A" || (ipv4 && len(types) != 1) || (!ipv4 && (len(types) != 2 || types[1] != "AAAA")) {
						t.Fatalf("fakeip rule %v", r)
					}
				}
				sets, _ := r["rule_set"].([]any)
				for _, site := range sets {
					key := site.(string)
					servers[key] = append(servers[key], r["server"].(string))
				}
			}
			if evaluated != tc.evaluate {
				t.Errorf("evaluate=%t", evaluated)
			}
			for _, site := range []string{"site-youtube", "site-geolocation-not-cn"} {
				if strings.Join(servers[site], ",") != "dns-fakeip,dns-remote" {
					t.Errorf("%s DNS %v", site, servers[site])
				}
			}
			if tc.routing == nil && (strings.Join(servers["site-private"], ",") != "dns-local" || strings.Join(servers["site-cn"], ",") != "dns-local") {
				t.Error("missing domestic DNS routing")
			}
			rules := cfg.Route.Rules
			n := len(rules)
			if n < 2 || rules[n-2]["action"] != "resolve" || rules[n-1]["rule_set"].([]any)[0] != "ip-cn" {
				t.Fatal("missing resolve immediately before ip-cn")
			}
		})
	}
}
