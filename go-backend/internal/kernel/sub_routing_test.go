package kernel

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/url"
	"slices"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

func TestSubscriptionRoutingPreview(t *testing.T) {
	p := SubscriptionRouting{
		Mode: "smart", LocalDNS: "ali", RemoteDNS: "quad9",
		Services: map[string]string{"ads": "reject", "ai": usGroup, "github": "auto", "google": "direct", "microsoft": "direct", "media": "proxy"},
		Direct:   "Example.COM. # comment\n*.example.com\n203.0.113.73/24\n2001:db8::/32",
		Proxy:    "domain:example.com\n*.dev.example.com\n203.0.113.0/25\n2001:db8:1234::/48\nprinter.lan\n10.0.0.1",
		Reject:   "domain:ads.dev.example.com\n203.0.113.99\n2001:db8:1234::1",
	}
	for _, host := range strings.Fields("www.jd.com api.m.jd.com img14.360buyimg.com s.jdcdn.com pay.jdpay.com www.douyin.com aweme.snssdk.com v3.douyinvod.com v26.douyincdn.com p3.douyinpic.com v9.idouyinvod.com p1.byteimg.com sf3-cdn-tos.douyinstatic.com www.12306.cn h5.m.taobao.com gw.alicdn.com img.taobaocdn.com cdn.tbcache.com m.taobao.net api.ele.me fuss10.elemecdn.com h5.elenet.me api.eleme.io app.fengniaojipei.net") {
		got, err := p.Preview(host)
		if err != nil || got.Source != "cn" || got.Target != "DIRECT" || got.DNS != "ali" || got.Conditional {
			t.Errorf("domestic host %s: %+v (%v)", host, got, err)
		}
	}
	for _, tc := range []struct{ host, target, value, dns, preferred string }{
		{"EXAMPLE.COM.", builderMain, "example.com", "quad9", ""},
		{"www.example.com", "DIRECT", "example.com", "ali", ""},
		{"a.dev.example.com", builderMain, "dev.example.com", "quad9", ""},
		{"ads.dev.example.com", "REJECT", "ads.dev.example.com", "reject", ""},
		{"a.ads.dev.example.com", builderMain, "dev.example.com", "quad9", ""},
		{"printer.lan", "DIRECT", "lan", "system", ""},
		{"10.0.0.1", "DIRECT", "10.0.0.0/8", "", ""},
		{"203.0.113.234", "DIRECT", "203.0.113.0/24", "", ""},
		{"203.0.113.4", builderMain, "203.0.113.0/25", "", ""},
		{"203.0.113.99", "REJECT", "203.0.113.99/32", "", ""},
		{"2001:db8:1234::1", "REJECT", "2001:db8:1234::1/128", "", ""},
		{"2001:db8:1234::2", builderMain, "2001:db8:1234::/48", "", ""},
		{"2001:db8:abcd::2", "DIRECT", "2001:db8::/32", "", ""},
		{"gemini.google.com", "AI 服务", "gemini.google.com", "quad9", usGroup},
		{"www.google.com", "DIRECT", "google.com", "ali", ""},
		{"github.com", "GitHub", "github.com", "quad9", "自动选择"},
		{"www.tiktok.com", "国外媒体", "tiktok.com", "quad9", builderMain},
		{"doubleclick.net", "REJECT", "doubleclick.net", "reject", ""},
	} {
		got, err := p.Preview(tc.host)
		if err != nil || got.Target != tc.target || got.Value != tc.value || got.DNS != tc.dns || got.Preferred != tc.preferred || got.Conditional {
			t.Errorf("preview %s: %+v (%v)", tc.host, got, err)
		}
	}
	for _, host := range []string{"notele.me", "taobao.com.fake", "img.elemecdn.com.fake", "notjd.com", "jd.com.test", "douyinvod.com.invalid", "a-notexample.com", "198.51.100.1"} {
		if got, err := p.Preview(host); err != nil || got.Source != "final" || got.Target != builderMain || !got.Conditional {
			t.Errorf("bad fallback for %s: %+v (%v)", host, got, err)
		}
	}
}

func TestSubscriptionRoutingValidation(t *testing.T) {
	for _, p := range []SubscriptionRouting{
		{Mode: "invalid"}, {Mode: "smart", LocalDNS: "8.8.8.8"}, {Mode: "smart", RemoteDNS: "http://example.org"},
		{Mode: "smart", Services: map[string]string{"ads": "fake"}}, {Mode: "smart", Services: map[string]string{"bad": "proxy"}},
		{Mode: "smart", Direct: "Example.com.\n", Reject: "*.example.com"},
		{Mode: "smart", Direct: "203.0.113.19/24", Proxy: "203.0.113.0/24"},
		{Mode: "smart", Proxy: "2001:db8::1", Reject: "2001:db8::1/128"},
		{Mode: "smart", Direct: strings.Repeat(" ", (64<<10)+1)},
	} {
		if err := (SubOptions{Rules: true, Routing: &p}).Validate(); err == nil {
			t.Errorf("accepted invalid policy %q", p.Mode)
		}
	}
	for _, bad := range []string{"https://test.com", "example.com:123", "example.com,REJECT", "*", "foo.*.com", "domain:*.bar.com", "not a host", "256.3.2.1", "1.2.3.4/33", "fe80::1%en0", "2001:db8::/129"} {
		p := SubscriptionRouting{Mode: "list", Reject: "# comment\n" + bad}
		if _, err := p.compile(); err == nil || !strings.Contains(err.Error(), "拦截名单第 2 行") {
			t.Errorf("entry %q: %v", bad, err)
		}
	}
	p := SubscriptionRouting{Mode: "list"}
	for i := range 500 {
		p.Direct += fmt.Sprintf("a%d.example.com\n", i)
	}
	p.Direct += "A0.EXAMPLE.COM.\n"
	if steps, err := p.exceptions(); err != nil || len(steps) != 500 {
		t.Fatalf("dedupe or limit: %d %v", len(steps), err)
	}
	p.Direct += "extra.example.com"
	if _, err := p.compile(); err == nil {
		t.Fatal("accepted more than 500 entries")
	}
}

func renderRouting(t *testing.T, format string, o SubOptions) string {
	t.Helper()
	b, _, err := Subscription(format, namedEndpoints("香港 01", "美国 01", "GitHub", "广告服务"), o)
	if err != nil {
		t.Fatalf("render %s: %v", format, err)
	}
	return b
}

func TestSubscriptionRoutingFormats(t *testing.T) {
	p := &SubscriptionRouting{
		Mode: "smart", Services: map[string]string{"ads": "reject", "github": "auto", "ai": usGroup},
		Direct: "domain:corp.example", Proxy: "203.0.113.1", Reject: "2001:db8::1/128",
	}
	o := SubOptions{Rules: true, Routing: p, RuleGroups: []string{"youtube"}}
	for _, format := range []string{FormatClash, FormatStash, FormatShadowrocket, FormatSurge, FormatLoon, FormatQX} {
		t.Run(format, func(t *testing.T) {
			body := renderRouting(t, format, o)
			var rules []string
			final := "FINAL,节点选择"
			want := []string{"DOMAIN-SUFFIX,lan,DIRECT", "DOMAIN,corp.example,DIRECT", "IP-CIDR,203.0.113.1/32,节点选择,no-resolve", "IP-CIDR6,2001:db8::1/128,REJECT,no-resolve", "DOMAIN-SUFFIX,doubleclick.net,REJECT", "DOMAIN-SUFFIX,github.com,GitHub", "DOMAIN-SUFFIX,360buyimg.com,DIRECT", "DOMAIN-SUFFIX,douyinvod.com,DIRECT"}
			switch format {
			case FormatClash, FormatStash, FormatShadowrocket:
				var cfg struct {
					Rules []string
					DNS   any
				}
				if err := yaml.Unmarshal([]byte(body), &cfg); err != nil {
					t.Fatal(err)
				}
				if (cfg.DNS != nil) != (format == FormatClash || format == FormatShadowrocket) {
					t.Error("unexpected DNS settings")
				}
				rules = cfg.Rules
				final = "MATCH,节点选择"
			case FormatSurge:
				rules = iniSection(body, "[Rule]")
				final += ",dns-failed"
				if !strings.Contains(body, "自动选择 = url-test,") {
					t.Error("missing automatic selection group")
				}
			case FormatLoon:
				rules = iniSection(body, "[Rule]")
			case FormatQX:
				rules = iniSection(body, "[filter_local]")
				want = []string{"host-suffix, lan, direct", "host, corp.example, direct", "ip-cidr, 203.0.113.1/32, 节点选择", "ip6-cidr, 2001:db8::1/128, reject", "host-suffix, doubleclick.net, reject", "host-suffix, github.com, GitHub", "host-suffix, 360buyimg.com, direct", "host-suffix, douyinvod.com, direct"}
				final = "final, 节点选择"
			}
			if len(rules) == 0 || rules[len(rules)-1] != final {
				t.Fatalf("missing final %q", final)
			}
			for _, w := range want {
				if i := slices.Index(rules, w); i < 0 {
					t.Errorf("missing inline rule %q", w)
				}
			}
			if strings.Contains(body, "YouTube") || strings.Contains(body, ruleFinalGroup) {
				t.Error("classic rules leaked into profile")
			}
			if format != FormatLoon && format != FormatQX {
				ads := map[string]string{FormatClash: "site-category-ads-all", FormatStash: "site-category-ads-all", FormatSurge: "/AdvertisingLite/", FormatShadowrocket: "list-advertisinglite"}[format]
				assertRuleOrder(t, strings.Join(rules, "\n"), "DOMAIN-SUFFIX,doubleclick.net,REJECT", ads, "DOMAIN-SUFFIX,github.com,GitHub", "DOMAIN-SUFFIX,qq.com,DIRECT")
			}
		})
	}
}

func TestSubscriptionRoutingModes(t *testing.T) {
	for _, tc := range []struct {
		mode, final       string
		service, domestic bool
	}{
		{"smart", builderMain, true, true}, {"list", "DIRECT", true, false}, {"proxy", builderMain, false, false}, {"direct", "DIRECT", false, false},
	} {
		t.Run(tc.mode, func(t *testing.T) {
			p := &SubscriptionRouting{Mode: tc.mode, Services: map[string]string{"ai": "auto"}, Reject: "block.test", ResolveCN: true}
			o := SubOptions{Rules: true, Routing: p}
			got, err := p.Preview("unknown.example")
			if err != nil || got.Target != tc.final || got.Conditional != tc.service {
				t.Fatalf("fallback: %+v %v", got, err)
			}
			for _, format := range []string{FormatClash, FormatStash, FormatShadowrocket, FormatSurge, FormatLoon, FormatQX, FormatSingbox} {
				body := renderRouting(t, format, o)
				if strings.Contains(body, "openai.com") != tc.service || strings.Contains(body, "douyin.com") != tc.domestic || !strings.Contains(body, "block.test") {
					t.Errorf("%s: wrong services or overrides", format)
				}
				if !tc.domestic && (strings.Contains(body, "GEOIP,CN,") || strings.Contains(body, "ChinaIPs") || strings.Contains(body, "site-cn")) {
					t.Errorf("%s: unexpected CN lookup", format)
				}
				final := "MATCH," + tc.final
				switch format {
				case FormatSurge, FormatLoon:
					final = "FINAL," + tc.final
				case FormatQX:
					final = "final, " + qxPolicy(tc.final)
				case FormatSingbox:
					final = `"final": "` + ruleTarget(tc.final, "direct") + `"`
				}
				if !strings.Contains(body, final) {
					t.Errorf("%s: missing %s", format, final)
				}
			}
		})
	}
}

func TestSubscriptionRoutingSingbox(t *testing.T) {
	p := &SubscriptionRouting{Mode: "smart", LocalDNS: "ali", RemoteDNS: "google", ProxyIPv4Only: true, ResolveCN: true,
		Services: map[string]string{"ai": usGroup, "github": "🇯🇵 日本", "ads": "reject", "google": "direct"},
		Proxy:    "domain:jd.com", Reject: "203.0.113.1"}
	body := renderRouting(t, FormatSingbox, SubOptions{Rules: true, Routing: p})
	type rule struct {
		Suffix                          []string `json:"domain_suffix"`
		Domains                         []string `json:"domain"`
		Prefixes                        []string `json:"ip_cidr"`
		Sets                            []string `json:"rule_set"`
		Types                           []string `json:"query_type"`
		Action, Outbound, Server, RCode string
	}
	var cfg struct {
		Outbounds []struct {
			Tag       string
			Outbounds []string
		}
		Route struct {
			Rules []rule
			Final string
		}
		DNS struct {
			Rules   []rule
			Final   string
			Servers []struct{ Tag, Server, Detour string }
		}
	}
	if err := json.Unmarshal([]byte(body), &cfg); err != nil {
		t.Fatal(err)
	}
	groups := map[string][]string{}
	for _, o := range cfg.Outbounds {
		if _, ok := groups[o.Tag]; ok {
			t.Errorf("duplicate tag %s", o.Tag)
		}
		groups[o.Tag] = o.Outbounds
	}
	for name, first := range map[string]string{"GitHub": builderMain, "AI 服务": usGroup} {
		if len(groups[name]) == 0 || groups[name][0] != first {
			t.Errorf("%s default: %v", name, groups[name])
		}
	}
	for name, members := range groups {
		for _, tag := range members {
			if _, ok := groups[tag]; !ok {
				t.Errorf("%s references missing %s", name, tag)
			}
		}
	}
	rules := cfg.Route.Rules
	n := len(rules)
	if n < 5 || rules[0].Action != "sniff" || rules[1].Action != "hijack-dns" || cfg.Route.Final != builderMain || !slices.Contains(rules[n-4].Sets, "site-cn") || !slices.Contains(rules[n-3].Sets, "site-geolocation-not-cn") || rules[n-2].Action != "resolve" || !slices.Contains(rules[n-1].Sets, "ip-cn") {
		t.Fatal("wrong order of sniffing, domain, resolution, or IP checks")
	}
	for match, want := range map[string]string{"360buyimg.com": "direct", "douyinvod.com": "direct", "gemini.google.com": "AI 服务", "google.com": "direct", "doubleclick.net": "reject", "203.0.113.1/32": "reject", "jd.com": builderMain} {
		got := ""
		for _, r := range rules {
			if slices.Contains(r.Suffix, match) || slices.Contains(r.Domains, match) || slices.Contains(r.Prefixes, match) {
				got = r.Outbound + r.Action
				break
			}
		}
		if got != want {
			t.Errorf("%s: got %q want %q", match, got, want)
		}
	}
	if len(cfg.DNS.Servers) != 4 || cfg.DNS.Servers[3].Tag != "dns-fakeip" || cfg.DNS.Servers[1].Server != "223.5.5.5" || cfg.DNS.Servers[1].Detour != "" || cfg.DNS.Servers[2].Server != "8.8.8.8" || cfg.DNS.Servers[2].Detour != builderMain || cfg.DNS.Final != "dns-remote" {
		t.Errorf("DNS servers: %+v", cfg.DNS.Servers)
	}
	seen := map[string]string{}
	for _, r := range cfg.DNS.Rules {
		if r.Server == "dns-fakeip" {
			if !slices.Equal(r.Types, []string{"A"}) {
				t.Errorf("proxy IPv4 filter: %+v", r)
			}
			continue
		}
		if len(r.Types) > 0 {
			if !slices.Equal(r.Types, []string{"AAAA", "HTTPS", "SVCB"}) || r.Action != "predefined" || r.RCode != "NOERROR" || slices.Contains(r.Suffix, "douyin.com") || slices.Contains(r.Sets, "site-cn") {
				t.Errorf("unexpected filter: %+v", r)
			}
		}
		for _, s := range append(append(slices.Clone(r.Suffix), r.Domains...), r.Sets...) {
			seen[s] = r.Server + r.RCode
		}
	}
	for name, want := range map[string]string{"lan": "dns-local", "jd.com": "dns-remote", ".jd.com": "dns-direct", "douyinvod.com": "dns-direct", "doubleclick.net": "NXDOMAIN", "site-cn": "dns-direct", "site-openai": "dns-remote", "ip-cn": ""} {
		if seen[name] != want {
			t.Errorf("DNS %s = %q want %q", name, seen[name], want)
		}
	}
}

func TestSubscriptionRoutingMihomoDNSAndGroups(t *testing.T) {
	p := &SubscriptionRouting{Mode: "smart", Direct: "google.com", Proxy: "domain:jd.com", Reject: "ads.example",
		Services: map[string]string{"ai": usGroup, "github": "🇯🇵 日本", "ads": "proxy", "youtube": "auto"},
		LocalDNS: "tencent", RemoteDNS: "quad9", ProxyIPv4Only: true, ResolveCN: true}
	o := SubOptions{Rules: true, Routing: p}
	body := renderRouting(t, FormatClash, o)
	var cfg struct {
		DNS struct {
			Policy     map[string]string `yaml:"nameserver-policy"`
			Nameserver []string
		}
		Groups []struct {
			Name    string
			Proxies []string
		} `yaml:"proxy-groups"`
		Proxies []struct{ Name string }
		Rules   []string
	}
	if err := yaml.Unmarshal([]byte(body), &cfg); err != nil {
		t.Fatal(err)
	}
	policies := cfg.DNS.Policy
	local, remote := "https://doh.pub/dns-query", "https://9.9.9.9/dns-query#节点选择&disable-ipv6=true&disable-qtype-64=true&disable-qtype-65=true"
	for name, want := range map[string]string{"+.lan": "system", "+.google.com": local, "+.gemini.google.com": "", "+.ads.example": "rcode://name_error", "jd.com": remote, ".jd.com": local, "+.jd.com": "", "+.douyinvod.com": local, "rule-set:site-cn": local, "rule-set:ip-cn": "", "+.openai.com": remote} {
		if policies[name] != want {
			t.Errorf("DNS %s=%q want %q", name, policies[name], want)
		}
	}
	if !slices.Equal(cfg.DNS.Nameserver, []string{local}) || !slices.Contains(cfg.Rules, "RULE-SET,ip-cn,DIRECT") {
		t.Error("wrong default DNS or IP lookup settings")
	}
	groups := map[string][]string{}
	for _, g := range cfg.Groups {
		groups[g.Name] = g.Proxies
	}
	for _, proxy := range cfg.Proxies {
		if _, ok := groups[proxy.Name]; ok {
			t.Errorf("proxy collides with group %s", proxy.Name)
		}
	}
	for name, first := range map[string]string{"广告服务": builderMain, "GitHub": builderMain, "AI 服务": usGroup, "YouTube": "自动选择"} {
		if members := groups[name]; len(members) == 0 || members[0] != first || slices.Contains(members, "🇯🇵 日本") {
			t.Errorf("invalid choices for %s: %v", name, members)
		}
	}
	p.ResolveCN, p.ProxyIPv4Only = false, false
	body = renderRouting(t, FormatClash, o)
	if strings.Contains(body, "disable-ipv6") || !strings.Contains(body, "RULE-SET,ip-cn,DIRECT,no-resolve") {
		t.Error("disabled compatibility options still applied")
	}
}

func TestSubscriptionRoutingServiceMembers(t *testing.T) {
	const hk, tw = "🇭🇰 香港", "🇹🇼 台湾"
	eps := namedEndpoints("香港入口", "香港中转台湾 → 台湾丽萨", "台湾丽萨", "香港入口")
	opts := SubOptions{Rules: true, Routing: &SubscriptionRouting{
		Mode: "smart", Services: map[string]string{"ai": "proxy", "github": tw},
	}}
	for _, format := range []string{FormatClash, FormatStash, FormatShadowrocket, FormatSingbox, FormatSurge, FormatLoon, FormatQX} {
		t.Run(format, func(t *testing.T) {
			body, _, err := Subscription(format, eps, opts)
			if err != nil {
				t.Fatal(err)
			}
			direct := "DIRECT"
			if format == FormatSingbox || format == FormatQX {
				direct = "direct"
			}
			nodes := []string{"香港入口", "香港中转台湾 → 台湾丽萨", "台湾丽萨", "香港入口 #2", direct}
			for name, prefix := range map[string][]string{
				"AI 服务":  {builderMain, "自动选择", hk, tw},
				"GitHub": {tw, builderMain, "自动选择", hk},
			} {
				want := append(prefix, nodes...)
				got := routingGroupMembers(t, body, format, name)
				if !slices.Equal(got, want) {
					t.Errorf("%s: got %v, want %v", name, got, want)
				}
			}
		})
	}
}

func routingGroupMembers(t *testing.T, body, format, name string) []string {
	t.Helper()
	switch format {
	case FormatSingbox:
		var cfg struct {
			Outbounds []struct {
				Tag       string
				Outbounds []string
			}
		}
		if err := json.Unmarshal([]byte(body), &cfg); err != nil {
			t.Fatal(err)
		}
		for _, g := range cfg.Outbounds {
			if g.Tag == name {
				return g.Outbounds
			}
		}
	case FormatClash, FormatStash, FormatShadowrocket:
		var cfg struct {
			Groups []struct {
				Name    string
				Proxies []string
			} `yaml:"proxy-groups"`
		}
		if err := yaml.Unmarshal([]byte(body), &cfg); err != nil {
			t.Fatal(err)
		}
		for _, g := range cfg.Groups {
			if g.Name == name {
				return g.Proxies
			}
		}
	default:
		section, prefix := "[Proxy Group]", name+" = select,"
		if format == FormatQX {
			section, prefix = "[policy]", "static = "+name+","
		}
		for _, line := range iniSection(body, section) {
			if members, ok := strings.CutPrefix(line, prefix); ok {
				parts := strings.Split(members, ",")
				for i := range parts {
					parts[i] = strings.TrimSpace(parts[i])
				}
				return parts
			}
		}
	}
	t.Fatalf("missing %s in %s", name, format)
	return nil
}

func TestSubscriptionRoutingServiceNodesRespectChain(t *testing.T) {
	for _, format := range []string{FormatClash, FormatSingbox, FormatSurge} {
		o := chainOpts
		o.ChainHideRelays, o.Rules = true, true
		o.Routing = &SubscriptionRouting{Mode: "smart", Services: map[string]string{"ai": "proxy"}}
		body, _, err := Subscription(format, chainEndpoints(), o)
		if err != nil {
			t.Fatal(err)
		}
		members := routingGroupMembers(t, body, format, "AI 服务")
		if !slices.Contains(members, "美国 落地 01") || slices.Contains(members, "香港 中转") {
			t.Errorf("%s: hidden relays must not be selectable in the service: %v", format, members)
		}
		o.Routing, o.RuleGroups = nil, []string{"ai"}
		body, _, err = Subscription(format, chainEndpoints(), o)
		if err != nil {
			t.Fatal(err)
		}
		if slices.Contains(routingGroupMembers(t, body, format, "AI 服务"), "美国 落地 01") {
			t.Errorf("%s: changed classic groups", format)
		}
	}
}

func TestSubscriptionRoutingCompatibility(t *testing.T) {
	p := &SubscriptionRouting{Mode: "smart", Services: map[string]string{"ai": "auto"}, Direct: "routing-only.example"}
	for _, tc := range []struct{ format, slot, tpl string }{
		{FormatClash, TemplateClash, clashTpl}, {FormatStash, TemplateClash, clashTpl},
		{FormatShadowrocket, TemplateShadowrocket, clashTpl},
		{FormatSingbox, TemplateSingbox, singboxTpl}, {FormatSurge, TemplateSurge, surgeTpl},
		{FormatBase64, "", ""}, {FormatPxLocal, "", ""},
	} {
		o := SubOptions{Rules: true, RuleGroups: []string{"ai"}, Templates: map[string]string{tc.slot: tc.tpl}}
		before := renderRouting(t, tc.format, o)
		o.Routing = p
		if after := renderRouting(t, tc.format, o); after != before {
			t.Errorf("%s: smart routing modified template or node-only export", tc.format)
		}
	}
	for _, format := range []string{FormatClash, FormatSingbox, FormatStash, FormatShadowrocket, FormatSurge, FormatLoon, FormatQX} {
		plain := renderRouting(t, format, SubOptions{})
		if got := renderRouting(t, format, SubOptions{Routing: p}); got != plain {
			t.Errorf("%s: applied routing while disabled", format)
		}
	}
}

func TestSubscriptionRoutingPairedNames(t *testing.T) {
	o := SubOptions{Rules: true, Routing: &SubscriptionRouting{Mode: "smart", Services: map[string]string{"github": "proxy", "ads": "auto"}}}
	yml := renderRouting(t, FormatClash, o)
	b, err := base64.StdEncoding.DecodeString(renderRouting(t, FormatBase64, o))
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"GitHub", "广告服务"} {
		if !strings.Contains(yml, `name: "`+name+` #2"`) || !strings.Contains(string(b), "#"+url.PathEscape(name+" #2")) {
			t.Errorf("paired feeds lost the node named %q", name)
		}
	}
}

func TestSubscriptionRoutingInlineOnly(t *testing.T) {
	p := &SubscriptionRouting{Mode: "smart", InlineOnly: true, ResolveCN: true, Services: map[string]string{"ai": "proxy"}}
	o := SubOptions{Rules: true, Routing: p}
	for _, format := range []string{FormatClash, FormatSingbox, FormatStash, FormatShadowrocket, FormatSurge, FormatLoon, FormatQX} {
		body := renderRouting(t, format, o)
		if strings.Contains(body, "raw.githubusercontent.com") || strings.Contains(body, "RULE-SET,") || strings.Contains(body, "GEOIP,CN") || strings.Contains(body, `"action": "resolve"`) {
			t.Errorf("%s still relies on downloaded rules", format)
		}
		if !strings.Contains(body, "jd.com") || !strings.Contains(body, "chatgpt.com") {
			t.Errorf("%s lost inline rules", format)
		}
	}
	if got, err := p.Preview("unknown.example"); err != nil || got.Conditional || got.Target != builderMain {
		t.Errorf("unexpected preview: %+v (%v)", got, err)
	}
}

func assertRuleOrder(t *testing.T, body string, parts ...string) {
	t.Helper()
	for _, part := range parts {
		_, tail, ok := strings.Cut(body, part)
		if !ok {
			t.Fatalf("missing or misplaced %q in sequence %v", part, parts)
		}
		body = tail
	}
}
