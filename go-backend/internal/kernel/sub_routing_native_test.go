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
	for _, s := range []string{"udp://192.168.1.1:53", "tls://dot.pub:853", "tls://one.one.one.one:853#节点选择", "127.0.0.1:9090", "fallback-filter", "fallback-lazy-query: false", "disable-ipv6=true", "mtu: 1400", "RULE-SET,ip-cn,DIRECT"} {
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
