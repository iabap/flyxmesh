package kernel

import (
	"maps"
	"strings"
)

// Routing rules in subscriptions (SubOptions.Rules): the profile gets
// policy groups per service, remote rule sets and, for Mihomo and sing-box,
// a DNS setup that keeps Chinese domains on domestic resolvers. Mihomo and
// sing-box download through the node selection group unless a GitHub mirror
// is configured. Mihomo reads MetaCubeX .mrs files and
// sing-box (1.12+) .srs files; Surge, Loon, Quantumult X and Shadowrocket
// read blackmatrix7 lists. With rules, Loon / QX / Shadowrocket get a full
// configuration instead of a node list (see share_clients.go).

const (
	ruleDirectGroup = "全球直连"
	ruleFinalGroup  = "漏网之鱼"

	metaRulesURL = "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/"
	listRulesURL = "https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/"
)

// What a rule group selects first.
const (
	pickProxy  = "proxy"
	pickUS     = "us" // the US region group, if any: AI services refuse HK
	pickDirect = "direct"
	pickReject = "reject"
)

// ruleSet names rule sets for every client: MetaCubeX geosite / geoip
// names and blackmatrix7 list names (the same in each client's directory).
type ruleSet struct {
	sites []string
	ips   []string
	lists []string
	// ipLists are blackmatrix7 IP lists for Loon and Quantumult X, whose
	// local GEOIP rule would run before the remote lists.
	ipLists []string
}

type ruleGroupDef struct {
	key, name string
	pick      string
	set       ruleSet
	// before routes these sets ahead of the group's own rules, e.g. the
	// Chinese Steam domains straight to DIRECT.
	before       ruleSet
	beforeTarget string
}

// ruleGroupDefs are the optional service groups, in rule order (a more
// specific set comes before one that contains it: YouTube before Google).
var ruleGroupDefs = []ruleGroupDef{
	{key: "ads", name: "广告拦截", pick: pickReject,
		set: ruleSet{sites: []string{"category-ads-all"}, lists: []string{"AdvertisingLite"}}},
	{key: "ai", name: "AI 服务", pick: pickUS,
		set: ruleSet{sites: []string{"openai", "anthropic", "google-gemini", "category-ai-!cn"}, lists: []string{"OpenAI", "Claude", "Gemini"}}},
	{key: "youtube", name: "YouTube", pick: pickProxy,
		set: ruleSet{sites: []string{"youtube"}, lists: []string{"YouTube"}}},
	{key: "netflix", name: "Netflix", pick: pickProxy,
		set: ruleSet{sites: []string{"netflix"}, ips: []string{"netflix"}, lists: []string{"Netflix"}}},
	{key: "media", name: "国外媒体", pick: pickProxy,
		set: ruleSet{sites: []string{"disney", "spotify", "tiktok"}, lists: []string{"Disney", "Spotify", "TikTok"}}},
	{key: "telegram", name: "Telegram", pick: pickProxy,
		set: ruleSet{sites: []string{"telegram"}, ips: []string{"telegram"}, lists: []string{"Telegram"}}},
	{key: "google", name: "Google", pick: pickProxy,
		set: ruleSet{sites: []string{"google"}, ips: []string{"google"}, lists: []string{"Google"}}},
	// GitHub belongs to Microsoft but is slow or blocked when direct.
	{key: "microsoft", name: "微软服务", pick: pickDirect,
		set:    ruleSet{sites: []string{"onedrive", "microsoft"}, lists: []string{"OneDrive", "Microsoft"}},
		before: ruleSet{sites: []string{"github"}, lists: []string{"GitHub"}}, beforeTarget: builderMain},
	{key: "apple", name: "苹果服务", pick: pickDirect,
		set: ruleSet{sites: []string{"apple"}, lists: []string{"Apple"}}},
	{key: "games", name: "游戏平台", pick: pickDirect,
		set:    ruleSet{sites: []string{"steam", "category-games"}, lists: []string{"Steam", "Game"}},
		before: ruleSet{sites: []string{"steam@cn", "category-games@cn"}, lists: []string{"SteamCN"}}, beforeTarget: "DIRECT"},
}

// RuleGroup is an optional service group, for the editor.
type RuleGroup struct {
	Key  string `json:"key"`
	Name string `json:"name"`
}

// RuleGroups lists the optional service groups in display order.
func RuleGroups() []RuleGroup {
	out := make([]RuleGroup, len(ruleGroupDefs))
	for i, d := range ruleGroupDefs {
		out[i] = RuleGroup{Key: d.key, Name: d.name}
	}
	return out
}

// NormalizeRuleGroups keeps the known keys, in display order.
func NormalizeRuleGroups(keys []string) []string {
	want := toSet(keys)
	out := []string{}
	for _, d := range ruleGroupDefs {
		if want[d.key] {
			out = append(out, d.key)
		}
	}
	return out
}

func enabledRuleGroups(opts SubOptions) []ruleGroupDef {
	want := toSet(opts.RuleGroups)
	var out []ruleGroupDef
	for _, d := range ruleGroupDefs {
		if want[d.key] {
			out = append(out, d)
		}
	}
	return out
}

// ruleStep routes a rule set to a group ("DIRECT" is the client's direct
// policy).
type ruleStep struct {
	set    ruleSet
	target string
	// Loon and Quantumult X load local matches separately from remote lists.
	matches []routingMatch
	source  string
	library string
	resolve bool // resolve a still-unmatched domain before testing this IP set
	// reject marks the ad step, which sing-box rejects outright: it has no
	// reject outbound to put in a group.
	reject    bool
	directDNS bool // selector defaults to direct
}

// ruleSteps lists the rules in order; the final rule (ruleFinalGroup) is
// left to each format.
func ruleSteps(opts SubOptions) []ruleStep {
	if opts.plan != nil {
		return opts.plan.steps
	}
	steps := []ruleStep{{set: privateRules, target: ruleDirectGroup}}
	for _, d := range enabledRuleGroups(opts) {
		if d.beforeTarget != "" {
			steps = append(steps, ruleStep{set: d.before, target: d.beforeTarget})
		}
		steps = append(steps, ruleStep{set: d.set, target: d.name, reject: d.pick == pickReject, directDNS: d.pick == pickDirect})
	}
	return append(steps, countrySteps(ruleDirectGroup, true)...)
}

var (
	privateRules = ruleSet{sites: []string{"private"}, ips: []string{"private"}, lists: []string{"Lan"}}
	cnSites      = ruleSet{sites: []string{"cn"}, lists: []string{"ChinaMaxNoIP"}}
	nonCNSites   = ruleSet{sites: []string{"geolocation-!cn"}, lists: []string{"Global"}}
	cnIPs        = ruleSet{ips: []string{"cn"}, ipLists: []string{"ChinaIPs"}}
)

// Classify known names before resolving the remaining ones for IP matching.
func countrySteps(direct string, resolve bool) []ruleStep {
	return []ruleStep{
		{source: "cn", set: cnSites, target: direct},
		{source: "noncn", set: nonCNSites, target: builderMain},
		{source: "cn", set: cnIPs, target: direct, resolve: resolve},
	}
}

// policyGroup is a select group in client-neutral form; "DIRECT" and
// "REJECT" are the client's built-in policies.
type policyGroup struct {
	name    string
	members []string
}

// rulePolicyGroups are the service groups plus the direct and final
// groups. regions are the region group names in the profile.
func rulePolicyGroups(opts SubOptions, regions, nodes []string) []policyGroup {
	proxies := append([]string{"节点选择", "自动选择"}, regions...)
	if opts.plan != nil {
		// Use the same visible, rendered names as the main selector. A service
		// can pin one node without changing other groups or exposing hidden relays.
		proxies = append(proxies, nodes...)
		var groups []policyGroup
		for _, service := range opts.plan.selectors {
			members := append(append([]string{}, proxies...), "DIRECT")
			for i, name := range members {
				if name == service.preferred {
					copy(members[1:i+1], members[:i])
					members[0] = name
					break
				}
			}
			groups = append(groups, policyGroup{service.name, members})
		}
		return groups
	}
	var out []policyGroup
	for _, d := range enabledRuleGroups(opts) {
		var members []string
		switch d.pick {
		case pickReject:
			members = []string{"REJECT", "DIRECT"}
		case pickDirect:
			members = append([]string{"DIRECT"}, proxies...)
		case pickUS:
			members = append(usFirst(proxies), "DIRECT")
		default:
			members = append(append([]string{}, proxies...), "DIRECT")
		}
		out = append(out, policyGroup{d.name, members})
	}
	return append(out,
		policyGroup{ruleDirectGroup, []string{"DIRECT", "节点选择"}},
		policyGroup{ruleFinalGroup, append(append([]string{}, proxies...), "DIRECT")})
}

// usGroup is the US region group's name (see regions).
const usGroup = "🇺🇸 美国"

// usFirst moves the US region group to the front.
func usFirst(names []string) []string {
	out := []string{}
	for _, n := range names {
		if n == usGroup {
			out = append(out, n)
		}
	}
	for _, n := range names {
		if n != usGroup {
			out = append(out, n)
		}
	}
	return out
}

// ruleGroupNames are every group name the rules can add, which node names
// must not take.
func ruleGroupNames() []string {
	out := []string{ruleDirectGroup, ruleFinalGroup}
	for _, d := range ruleGroupDefs {
		out = append(out, d.name)
	}
	return out
}

// ruleSetTag names a rule set in a profile: "site-geolocation-not-cn".
func ruleSetTag(kind, name string) string {
	return kind + "-" + strings.NewReplacer("-!", "-not-", "@", "-").Replace(name)
}

func applyRuleMirror(u, mirror string) string {
	if mirror != "" {
		return strings.TrimSuffix(mirror, "/") + "/" + u
	}
	return u
}

func metaRuleURL(branch, kind, name, ext string) string {
	return metaRulesURL + branch + "/geo/" + kind + "/" + name + ext
}

// listRuleURL is a blackmatrix7 list in a client's directory ("Surge",
// "Loon", "QuantumultX", "Clash").
func listRuleURL(dir, name, ext string) string {
	return listRulesURL + dir + "/" + name + "/" + name + ext
}

// ruleTarget maps a step target to a client's direct policy name.
func ruleTarget(target, direct string) string {
	if target == "DIRECT" {
		return direct
	}
	return target
}

// ---- Mihomo ----

var (
	domesticDoH     = []string{"https://dns.alidns.com/dns-query", "https://doh.pub/dns-query"}
	foreignDoH      = []string{"https://1.1.1.1/dns-query", "https://8.8.8.8/dns-query"}
	clashForeignDoH = []string{"https://1.1.1.1/dns-query#" + builderMain, "https://8.8.8.8/dns-query#" + builderMain}
)

// clashRules returns the rule providers and rules for a Mihomo profile;
// yamlSets writes the rule sets as YAML for Stash, which cannot read .mrs.
func clashRules(opts SubOptions, yamlSets bool) (yamlNode, []interface{}) {
	return clashRuleSteps(ruleSteps(opts), opts.finalTarget(), opts.RuleSetMirror, yamlSets)
}

func clashRuleSteps(steps []ruleStep, final, mirror string, yamlSets bool) (yamlNode, []interface{}) {
	format, ext := "mrs", ".mrs"
	if yamlSets {
		format, ext = "yaml", ".yaml"
	}
	providers := yamlNode{}
	seen := map[string]bool{}
	provider := func(kind, name string) string {
		tag := ruleSetTag(kind, name)
		if !seen[tag] {
			seen[tag] = true
			behavior, dir := "domain", "geosite"
			if kind == "ip" {
				behavior, dir = "ipcidr", "geoip"
			}
			def := yamlNode{
				{"type", "http"}, {"behavior", behavior}, {"format", format},
				{"url", applyRuleMirror(metaRuleURL("meta", dir, name, ext), mirror)},
				{"path", "./ruleset/" + tag + ext}, {"interval", 86400},
			}
			if mirror == "" {
				def = append(def, yamlField{"proxy", builderMain})
			}
			providers = append(providers, yamlField{tag, def})
		}
		return tag
	}
	var rules []interface{}
	for _, s := range steps {
		for _, m := range s.matches {
			rules = append(rules, m.native(s.target))
		}
		for _, n := range s.set.sites {
			rules = append(rules, "RULE-SET,"+provider("site", n)+","+s.target)
		}
		for _, n := range s.set.ips {
			line := "RULE-SET," + provider("ip", n) + "," + s.target
			if !s.resolve {
				line += ",no-resolve"
			}
			rules = append(rules, line)
		}
	}
	return providers, append(rules, "MATCH,"+final)
}

func clashFakeIPFilter(extra ...string) []string {
	return append(strings.Fields(`
		+.lan +.local +.localhost +.localdomain +.arpa +.home.arpa +.internal +.intranet
		+.msftconnecttest.com +.msftncsi.com captive.apple.com connectivitycheck.gstatic.com
		time.*.com time.*.gov time.*.edu.cn time.*.apple.com ntp.*.com +.pool.ntp.org
		+.stun.*.* +.stun.*.*.* +.stun.*.*.*.* localhost.ptlogin2.qq.com localhost.sec.qq.com
		+.srv.nintendo.net +.stun.playstation.net xbox.*.microsoft.com +.xboxlive.com
		+.battlenet.com.cn +.wotgame.cn proxy.golang.org lens.l.google.com
	`), extra...)
}

func clashFallbackFilter() yamlNode {
	return yamlNode{{"geoip", true}, {"geoip-code", "CN"},
		{"ipcidr", []string{"240.0.0.0/4", "0.0.0.0/32", "127.0.0.1/8"}}}
}

// Build DNS references from the providers actually emitted, including for
// custom recipes that omit one or more of the country/private categories.
func clashRuleSettings(providers yamlNode) yamlNode {
	available := map[string]bool{}
	for _, provider := range providers {
		available[provider.Key] = true
	}
	var local, extra []string
	var policy yamlNode
	for _, tag := range []string{"site-private", "site-cn"} {
		if available[tag] {
			local = append(local, tag)
		}
	}
	if len(local) > 0 {
		key := "rule-set:" + strings.Join(local, ",")
		extra = append(extra, key)
		policy = append(policy, yamlField{key, domesticDoH})
	}
	if available["site-geolocation-not-cn"] {
		policy = append(policy, yamlField{"rule-set:site-geolocation-not-cn", clashForeignDoH})
	}
	dns := yamlNode{
		{"enable", true}, {"ipv6", true}, {"enhanced-mode", "fake-ip"},
		{"fake-ip-range", "198.18.0.1/16"}, {"fake-ip-filter", clashFakeIPFilter(extra...)},
		{"respect-rules", true},
		{"default-nameserver", []string{"223.5.5.5", "119.29.29.29"}},
		{"proxy-server-nameserver", domesticDoH},
		{"direct-nameserver", domesticDoH}, {"direct-nameserver-follow-policy", true},
		{"nameserver", domesticDoH}, {"fallback", clashForeignDoH}, {"fallback-filter", clashFallbackFilter()},
	}
	if len(policy) > 0 {
		dns = append(dns, yamlField{"nameserver-policy", policy})
	}
	return clashDNSSettings(dns)
}

func clashDNSSettings(dns yamlNode) yamlNode {
	return yamlNode{
		{"unified-delay", true},
		{"tcp-concurrent", true},
		{"dns", dns},
		{"sniffer", yamlNode{
			{"enable", true},
			{"parse-pure-ip", true},
			{"sniff", yamlNode{
				{"HTTP", yamlNode{{"ports", []interface{}{80, "8080-8880"}}, {"override-destination", true}}},
				{"TLS", yamlNode{{"ports", []interface{}{443, 8443}}}},
				{"QUIC", yamlNode{{"ports", []interface{}{443, 8443}}}},
			}},
		}},
	}
}

// ---- sing-box ----

// singboxRules returns the route rules (after sniff / hijack-dns), the
// remote rule sets and the DNS section for a sing-box 1.12+ profile.
func singboxRules(opts SubOptions) ([]interface{}, []interface{}, map[string]interface{}) {
	steps := ruleSteps(opts)
	private := ruleDirectGroup
	if opts.plan != nil {
		private = "direct"
	}
	rules, sets := singboxRuleSteps(steps, private, opts.RuleSetMirror)
	if opts.plan != nil {
		return rules, sets, smartSingboxDNS(opts)
	}
	return rules, sets, singboxRuleDNS(steps)
}

func singboxRuleSteps(steps []ruleStep, private, mirror string) ([]interface{}, []interface{}) {
	sets := []interface{}{}
	seen := map[string]bool{}
	ruleSetTags := func(s ruleSet) []string {
		var tags []string
		add := func(kind, dir, name string) {
			tag := ruleSetTag(kind, name)
			tags = append(tags, tag)
			if !seen[tag] {
				seen[tag] = true
				def := obj{"type": "remote", "tag": tag, "format": "binary",
					"url": applyRuleMirror(metaRuleURL("sing", dir, name, ".srs"), mirror), "update_interval": "1d"}
				if mirror == "" {
					def["download_detour"] = builderMain
				}
				sets = append(sets, def)
			}
		}
		for _, n := range s.sites {
			add("site", "geosite", n)
		}
		for _, n := range s.ips {
			add("ip", "geoip", n)
		}
		return tags
	}
	rules := []interface{}{obj{"ip_is_private": true, "outbound": private}}
	for _, s := range steps {
		if s.resolve {
			rules = append(rules, obj{"action": "resolve"})
		}
		rule := obj{}
		if tags := ruleSetTags(s.set); len(tags) > 0 {
			rule["rule_set"] = tags
		}
		for _, m := range s.matches {
			values, _ := rule[m.kind].([]string)
			rule[m.kind] = append(values, m.value)
		}
		if s.reject || s.target == "REJECT" {
			rule["action"] = "reject"
		} else {
			rule["outbound"] = ruleTarget(s.target, "direct")
		}
		rules = append(rules, rule)
	}
	return rules, sets
}

// Classic and builder DNS follow the selected services' default policies.
// Only geosite providers can classify a query before it has an IP answer.
func singboxRuleDNS(steps []ruleStep) obj {
	servers := []obj{
		{"type": "https", "tag": "dns-local", "server": "223.5.5.5"},
		{"type": "https", "tag": "dns-remote", "server": "1.1.1.1", "detour": builderMain},
		singboxFakeIP(false),
	}
	rules := []obj{}
	for _, s := range steps {
		match := obj{}
		var tags []string
		for _, site := range s.set.sites {
			tags = append(tags, ruleSetTag("site", site))
		}
		if len(tags) > 0 {
			match["rule_set"] = tags
		}
		for _, m := range s.matches {
			if m.kind != "ip_cidr" {
				values, _ := match[m.kind].([]string)
				match[m.kind] = append(values, m.value)
			}
		}
		if len(match) == 0 {
			continue
		}
		switch {
		case s.reject || s.target == "REJECT":
			match["action"], match["rcode"] = "predefined", "NXDOMAIN"
		case s.directDNS || s.target == "DIRECT" || s.target == ruleDirectGroup:
			match["action"], match["server"] = "route", "dns-local"
		default:
			rules = append(rules, fakeIPRule(maps.Clone(match), false))
			match["action"], match["server"] = "route", "dns-remote"
		}
		rules = append(rules, match)
	}
	return obj{"servers": servers, "rules": rules, "final": "dns-remote", "independent_cache": true, "reverse_mapping": true}
}

// ---- Surge ----

func surgeRules(opts SubOptions) []string {
	var lines []string
	for _, s := range ruleSteps(opts) {
		for _, m := range s.matches {
			lines = append(lines, m.native(s.target))
		}
		for _, n := range s.set.lists {
			lines = append(lines, "RULE-SET,"+applyRuleMirror(listRuleURL("Surge", n, ".list"), opts.RuleSetMirror)+","+s.target)
		}
		if s.source == "cn" && len(s.set.ips) > 0 {
			lines = append(lines, "GEOIP,CN,"+s.target)
		}
	}
	return append(lines, "FINAL,"+opts.finalTarget()+",dns-failed")
}
