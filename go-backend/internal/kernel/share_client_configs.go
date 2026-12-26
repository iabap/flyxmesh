package kernel

import "strings"

// Full configurations for the iOS clients, served instead of their node
// lists when the subscription has rules (SubOptions.Rules). Their node
// lists cannot carry groups or rules; a configuration replaces the user's
// whole configuration in the client.
//
// Loon and Quantumult X get their own configuration formats with the
// nodes written in; Shadowrocket gets a Clash YAML configuration, which it
// documents as supported together with the nodes in it.

const testURL = "http://www.gstatic.com/generate_204"

const surgeGeneral = `[General]
loglevel = notify
ipv6 = true
dns-server = 223.5.5.5, 119.29.29.29, system
doh-server = https://dns.alidns.com/dns-query, https://doh.pub/dns-query
skip-proxy = 127.0.0.1, 192.168.0.0/16, 10.0.0.0/8, 172.16.0.0/12, 100.64.0.0/10, localhost, *.local
tun-excluded-routes = 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 255.255.255.255/32
internet-test-url = http://www.gstatic.com/generate_204
proxy-test-url = http://www.gstatic.com/generate_204
test-timeout = 3`

// clientGroup is a policy group in client-neutral form: auto groups test
// latency, the others are picked by hand. "DIRECT" / "REJECT" are the
// client's built-in policies.
type clientGroup struct {
	name    string
	auto    bool
	members []string
}

// clientGroups are the node selection, auto, rule and region groups for
// the nodes (by their names in the configuration).
func clientGroups(names []string, opts SubOptions) []clientGroup {
	var regionNames []string
	var regionGroupsOut []clientGroup
	for _, g := range regionGroups(names) {
		regionNames = append(regionNames, g.name)
		regionGroupsOut = append(regionGroupsOut, clientGroup{g.name, true, g.members})
	}
	sel := append(append([]string{"自动选择"}, regionNames...), names...)
	auto := clientGroup{"自动选择", true, names}
	if len(names) == 0 {
		sel = []string{"DIRECT"}
		auto = clientGroup{"自动选择", false, []string{"DIRECT"}}
	}
	out := []clientGroup{{"节点选择", false, sel}, auto}
	for _, g := range rulePolicyGroups(opts, regionNames, names) {
		out = append(out, clientGroup{g.name, false, g.members})
	}
	return append(out, regionGroupsOut...)
}

// ---- Loon ----

func loonConfig(endpoints []Endpoint, opts SubOptions) string {
	var proxies, names []string
	for _, e := range endpoints {
		if p, ok := endpointProxy(e); ok {
			if line, ok := loonLine(p); ok {
				proxies = append(proxies, line)
				names = append(names, loonName(p))
			}
		}
	}
	lines := []string{
		"[General]",
		"ipv6 = true",
		"dns-server = system,223.5.5.5,119.29.29.29",
		"doh-server = " + strings.Join(domesticDoH, ","),
		"skip-proxy = 192.168.0.0/16,10.0.0.0/8,172.16.0.0/12,localhost,*.local",
		"bypass-tun = 10.0.0.0/8,100.64.0.0/10,127.0.0.0/8,169.254.0.0/16,172.16.0.0/12,192.168.0.0/16,224.0.0.0/4,255.255.255.255/32",
		"proxy-test-url = " + testURL,
		"test-timeout = 3",
		"",
		"[Proxy]",
	}
	lines = append(lines, proxies...)
	lines = append(lines, "", "[Proxy Group]")
	for _, g := range clientGroups(names, opts) {
		if g.auto {
			lines = append(lines, g.name+" = url-test,"+strings.Join(g.members, ",")+",url = "+testURL+",interval = 600,tolerance=50")
		} else {
			lines = append(lines, g.name+" = select,"+strings.Join(g.members, ","))
		}
	}
	// Keep the IP list remote so it does not precede service-specific lists.
	lines = append(lines, "", "[Rule]")
	for _, s := range ruleSteps(opts) {
		for _, m := range s.matches {
			lines = append(lines, m.native(s.target))
		}
	}
	lines = append(lines, "FINAL,"+opts.finalTarget(), "", "[Remote Rule]")
	for _, s := range ruleSteps(opts) {
		for _, n := range append(append([]string{}, s.set.lists...), s.set.ipLists...) {
			lines = append(lines, applyRuleMirror(listRuleURL("Loon", n, ".list"), opts.RuleSetMirror)+",policy="+s.target+",tag="+n+",enabled=true")
		}
	}
	return strings.Join(lines, "\n") + "\n"
}

// ---- Quantumult X ----

// qxPolicy maps a built-in policy to Quantumult X's lower-case name.
func qxPolicy(name string) string {
	switch name {
	case "DIRECT":
		return "direct"
	case "REJECT":
		return "reject"
	}
	return name
}

func qxConfig(endpoints []Endpoint, opts SubOptions) string {
	var servers, names []string
	for _, e := range endpoints {
		if p, ok := endpointProxy(e); ok {
			if line, ok := qxLine(p); ok {
				servers = append(servers, line)
				names = append(names, qxName(p))
			}
		}
	}
	lines := []string{
		"[general]",
		"server_check_url = " + testURL,
		"",
		"[dns]",
		"server = 223.5.5.5",
		"server = 119.29.29.29",
		"",
		"[policy]",
	}
	for _, g := range clientGroups(names, opts) {
		members := make([]string, len(g.members))
		for i, m := range g.members {
			members[i] = qxPolicy(m)
		}
		if g.auto {
			lines = append(lines, "url-latency-benchmark = "+g.name+", "+strings.Join(members, ", ")+
				", check-interval=600, alive-checking=false, tolerance=50")
		} else {
			lines = append(lines, "static = "+g.name+", "+strings.Join(members, ", "))
		}
	}
	lines = append(lines, "", "[server_remote]", "", "[filter_remote]")
	for _, s := range ruleSteps(opts) {
		for _, n := range append(append([]string{}, s.set.lists...), s.set.ipLists...) {
			lines = append(lines, applyRuleMirror(listRuleURL("QuantumultX", n, ".list"), opts.RuleSetMirror)+", tag="+n+", force-policy="+qxPolicy(s.target)+
				", update-interval=86400, opt-parser=false, enabled=true")
		}
	}
	lines = append(lines, "", "[rewrite_remote]", "", "[server_local]")
	lines = append(lines, servers...)
	lines = append(lines, "", "[filter_local]")
	for _, s := range ruleSteps(opts) {
		for _, m := range s.matches {
			kind := "host-suffix"
			if m.kind == "domain" {
				kind = "host"
			} else if m.kind == "ip_cidr" {
				kind = "ip-cidr"
				if strings.Contains(m.value, ":") {
					kind = "ip6-cidr"
				}
			}
			lines = append(lines, kind+", "+m.value+", "+qxPolicy(s.target))
		}
	}
	lines = append(lines, "final, "+qxPolicy(opts.finalTarget()), "", "[rewrite_local]", "", "[mitm]")
	return strings.Join(lines, "\n") + "\n"
}

// ---- Shadowrocket ----

// shadowrocketConfig is a Clash YAML configuration. Groups name the relay
// directly in chained copies (see shadowrocketProxies), so there are no
// chain groups.
func shadowrocketConfig(endpoints []Endpoint, opts SubOptions) string {
	proxies, names := shadowrocketProxies(endpoints)
	var groups []interface{}
	for _, g := range clientGroups(names, opts) {
		node := yamlNode{{"name", g.name}, {"type", "select"}}
		if g.auto {
			node = yamlNode{{"name", g.name}, {"type", "url-test"}, {"url", testURL}, {"interval", 600}, {"tolerance", 50}}
		}
		groups = append(groups, append(node, yamlField{"proxies", g.members}))
	}
	providers := yamlNode{}
	seen := map[string]bool{}
	var rules []interface{}
	for _, s := range ruleSteps(opts) {
		for _, m := range s.matches {
			rules = append(rules, m.native(s.target))
		}
		for _, n := range s.set.lists {
			tag := "list-" + strings.ToLower(n)
			if !seen[tag] {
				seen[tag] = true
				providers = append(providers, yamlField{tag, yamlNode{
					{"type", "http"}, {"behavior", "classical"},
					{"url", applyRuleMirror(listRuleURL("Clash", n, ".yaml"), opts.RuleSetMirror)},
					{"path", "./ruleset/" + tag + ".yaml"}, {"interval", 86400},
				}})
			}
			rules = append(rules, "RULE-SET,"+tag+","+s.target)
		}
		if s.source == "cn" && len(s.set.ips) > 0 {
			rules = append(rules, "GEOIP,CN,"+s.target)
		}
	}
	rules = append(rules, "MATCH,"+opts.finalTarget())
	return marshalYAML(yamlNode{
		{"mode", "rule"}, {"unified-delay", true},
		{"dns", yamlNode{
			{"enable", true}, {"ipv6", true}, {"enhanced-mode", "fake-ip"}, {"fake-ip-range", "198.18.0.1/16"},
			{"default-nameserver", []string{"223.5.5.5", "119.29.29.29"}},
			{"nameserver", domesticDoH}, {"fallback", foreignDoH},
			{"fallback-filter", yamlNode{{"geoip", true}, {"geoip-code", "CN"}}},
		}},
		{"proxies", proxies},
		{"proxy-groups", groups},
		{"rule-providers", providers},
		{"rules", rules},
	})
}
