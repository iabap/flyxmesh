package kernel

import (
	"net"
	"strings"
)

type routingResolver struct{ address, hostname string }

var routingDNS = map[string]routingResolver{
	"ali":        {"223.5.5.5", "dns.alidns.com"},
	"tencent":    {"1.12.12.12", "doh.pub"},
	"cloudflare": {"1.1.1.1", "cloudflare-dns.com"},
	"google":     {"8.8.8.8", "dns.google"},
	"quad9":      {"9.9.9.9", "dns.quad9.net"},
}

func (p *SubscriptionRouting) dnsFor(source, target string) string {
	switch {
	case (source == "intranet" || source == "lan") && p.IntranetDNS != "":
		return "intranet"
	case source == "lan":
		return "system"
	case target == "REJECT":
		return "reject"
	case target == "DIRECT":
		return firstNonEmptyString(p.LocalDNS, "system")
	default:
		return firstNonEmptyString(p.RemoteDNS, "cloudflare")
	}
}

func (p *SubscriptionRouting) transport(provider string) (string, string) {
	transport := p.RemoteTransport
	if provider == p.LocalDNS {
		transport = p.LocalTransport
	}
	if transport == "dot" {
		switch provider {
		case "tencent":
			return "tls", "dot.pub"
		case "cloudflare":
			return "tls", "one.one.one.one"
		}
		return "tls", routingDNS[provider].hostname
	}
	return "https", routingDNS[provider].hostname
}

// One ordered set of DNS choices for both clients. Only domain rules belong
// here. An IP rule set is a response filter in sing-box and cannot decide
// which resolver should be asked for a name.
type dnsStep struct {
	domains, suffixes, sites []string
	resolver                 string
}

func (o SubOptions) dnsSteps() []dnsStep {
	var steps []dnsStep
	covered := map[string]bool{}
	exact := map[string]bool{}
	for _, s := range o.plan.steps {
		step := dnsStep{resolver: o.Routing.dnsFor(s.source, s.target)}
		for _, match := range s.matches {
			if match.kind == "ip_cidr" {
				continue
			}
			// Mihomo uses the most specific domain in its trie. Exclude
			// built-ins already covered by a higher-priority exception.
			shadowed := false
			for name := match.value; name != ""; {
				if covered[name] {
					shadowed = true
					break
				}
				_, name, _ = strings.Cut(name, ".")
			}
			if shadowed {
				continue
			}
			if match.kind == "domain" {
				if exact[match.value] {
					continue
				}
				exact[match.value] = true
				step.domains = append(step.domains, match.value)
			} else {
				covered[match.value] = true
				name := match.value
				if exact[name] {
					// A leading dot selects subdomains only in both clients.
					name = "." + name
				}
				step.suffixes = append(step.suffixes, name)
			}
		}
		for _, site := range s.set.sites {
			step.sites = append(step.sites, ruleSetTag("site", site))
		}
		if len(step.domains)+len(step.suffixes)+len(step.sites) > 0 {
			steps = append(steps, step)
		}
	}
	return steps
}

func smartClashSettings(o SubOptions) yamlNode {
	p := o.Routing
	nameserver := func(provider string) string {
		switch provider {
		case "system":
			return "system"
		case "intranet":
			return "udp://" + net.JoinHostPort(p.IntranetDNS, "53")
		case "reject":
			return "rcode://name_error"
		}
		addr := routingDNS[provider]
		kind, hostname := p.transport(provider)
		server := "https://" + addr.address + "/dns-query"
		if kind == "tls" {
			server = "tls://" + hostname + ":853"
		}
		if provider == p.dnsFor("", "DIRECT") {
			if kind == "tls" {
				return server
			}
			return "https://" + addr.hostname + "/dns-query"
		}
		// Explicit detour prevents a direct fallback or country rule from
		// changing how a remote resolver is reached. Bootstrap stays local.
		server += "#" + builderMain
		if p.proxyIPv4() {
			server += "&disable-ipv6=true&disable-qtype-64=true&disable-qtype-65=true"
		}
		return server
	}
	policy := yamlNode{}
	for _, s := range o.dnsSteps() {
		server := nameserver(s.resolver)
		for _, domain := range s.domains {
			policy = append(policy, yamlField{domain, server})
		}
		for _, suffix := range s.suffixes {
			if !strings.HasPrefix(suffix, ".") {
				suffix = "+." + suffix
			}
			policy = append(policy, yamlField{suffix, server})
		}
		if len(s.sites) > 0 {
			policy = append(policy, yamlField{"rule-set:" + strings.Join(s.sites, ","), server})
		}
	}
	local := nameserver(p.dnsFor("", "DIRECT"))
	primary := []string{nameserver(p.dnsFor("", o.plan.final))}
	proxyDNS := domesticDoH
	if local != "system" {
		proxyDNS = []string{local}
		for _, fallback := range domesticDoH {
			if fallback != local {
				proxyDNS = append(proxyDNS, fallback)
			}
		}
	}
	var extra []string
	if p.Mode == "smart" && !p.InlineOnly {
		extra = append(extra, "rule-set:site-private,site-cn")
	}
	for _, step := range o.plan.steps {
		if step.source == "intranet" {
			for _, m := range step.matches {
				extra = append(extra, "+."+m.value)
			}
		}
	}
	if p.resolveUnknown() {
		primary = domesticDoH
		if p.LocalDNS != "" {
			primary = []string{local}
		}
	}
	dns := yamlNode{
		{"enable", true}, {"ipv6", p.IPv6 != "ipv4"}, {"enhanced-mode", "fake-ip"},
		{"fake-ip-range", "198.18.0.1/16"}, {"fake-ip-filter", clashFakeIPFilter(extra...)},
		{"respect-rules", true},
		{"default-nameserver", []string{"223.5.5.5", "119.29.29.29"}},
		{"proxy-server-nameserver", proxyDNS},
		{"direct-nameserver", []string{local}}, {"direct-nameserver-follow-policy", true},
		{"nameserver", primary}, {"nameserver-policy", policy},
	}
	if p.resolveUnknown() {
		dns = append(dns, yamlField{"fallback", []string{nameserver(p.dnsFor("", builderMain))}},
			yamlField{"fallback-filter", clashFallbackFilter()})
	}
	return clashDNSSettings(dns)
}

func (p *SubscriptionRouting) resolveUnknown() bool {
	return p.Mode == "smart" && !p.InlineOnly && (p.ResolveCN || p.ParallelDNS)
}

func singboxFakeIP(ipv4Only bool) obj {
	server := obj{"type": "fakeip", "tag": "dns-fakeip", "inet4_range": "198.18.0.0/15"}
	if !ipv4Only {
		server["inet6_range"] = "fc00::/18"
	}
	return server
}

func fakeIPRule(match obj, ipv4Only bool) obj {
	types := []string{"A"}
	if !ipv4Only {
		types = append(types, "AAAA")
	}
	match["action"], match["server"] = "route", "dns-fakeip"
	match["query_type"], match["rewrite_ttl"] = types, 1
	return match
}

func smartSingboxDNS(o SubOptions) obj {
	p := o.Routing
	local, remote := p.dnsFor("", "DIRECT"), p.dnsFor("", builderMain)
	servers := []obj{{"type": "local", "tag": "dns-local"}}
	tags := map[string]string{"system": "dns-local", remote: "dns-remote"}
	if p.IntranetDNS != "" {
		tags["intranet"] = "dns-intranet"
		servers = append(servers, obj{"type": "udp", "tag": "dns-intranet", "server": p.IntranetDNS})
	}
	if local != "system" {
		tags[local] = "dns-direct"
	}
	for _, provider := range []string{local, remote} {
		if provider == "system" {
			continue
		}
		resolver := routingDNS[provider]
		kind, hostname := p.transport(provider)
		server := obj{
			"type": kind, "tag": tags[provider], "server": resolver.address,
			"tls": obj{"enabled": true, "server_name": hostname},
		}
		if provider == remote {
			server["detour"] = builderMain
		}
		servers = append(servers, server)
	}

	servers = append(servers, singboxFakeIP(p.IPv6 == "ipv4"))
	var rules []obj
	if p.IPv6 == "ipv4" {
		rules = append(rules, obj{"query_type": []string{"AAAA", "HTTPS", "SVCB"}, "action": "predefined", "rcode": "NOERROR"})
	}
	if p.Tailscale && o.SingboxSnell {
		servers = append(servers, obj{"type": "tailscale", "tag": "dns-tailscale", "endpoint": tailscaleEndpoint})
		rules = append(rules, obj{"preferred_by": "dns-tailscale", "action": "route", "server": "dns-tailscale"})
	}
	add := func(s dnsStep, final bool) {
		match := func() obj {
			rule := obj{}
			if len(s.domains) > 0 {
				rule["domain"] = s.domains
			}
			if len(s.suffixes) > 0 {
				rule["domain_suffix"] = s.suffixes
			}
			if len(s.sites) > 0 {
				rule["rule_set"] = s.sites
			}
			return rule
		}
		if s.resolver == remote && p.proxyIPv4() {
			rule := match()
			rule["query_type"] = []string{"AAAA", "HTTPS", "SVCB"}
			rule["action"], rule["rcode"] = "predefined", "NOERROR"
			rules = append(rules, rule)
		}
		// On older clients the unresolved fallback must still return real
		// addresses for the route's subsequent CN IP check.
		if s.resolver == remote && (!final || !p.resolveUnknown()) {
			rules = append(rules, fakeIPRule(match(), p.proxyIPv4() || p.IPv6 == "ipv4"))
		}
		if final {
			return
		}
		rule := match()
		if s.resolver == "reject" {
			rule["action"], rule["rcode"] = "predefined", "NXDOMAIN"
		} else {
			rule["action"], rule["server"] = "route", tags[s.resolver]
		}
		rules = append(rules, rule)
	}
	for _, s := range o.dnsSteps() {
		add(s, false)
	}
	final := p.dnsFor("", o.plan.final)
	if p.resolveUnknown() && o.SingboxSnell {
		// Only unknown A/AAAA queries leave both resolver paths. The
		// speculative remote answer is held for up to 500 ms while a
		// local CN response still has a chance to win.
		types := []string{"A"}
		if p.IPv6 != "ipv4" {
			types = append(types, "AAAA")
		}
		rules = append(rules,
			obj{"query_type": types, "action": "evaluate", "server": tags[local], "timeout": "500ms"},
			obj{"query_type": types, "match_response": true, "rule_set": ruleSetTag("ip", "cn"), "race": true, "action": "respond"},
		)
		if p.proxyIPv4() {
			rules = append(rules, obj{"query_type": []string{"AAAA", "HTTPS", "SVCB"}, "action": "predefined", "rcode": "NOERROR"})
		}
		rules = append(rules, obj{"query_type": types, "action": "route", "server": tags[remote], "speculative": true})
	} else {
		add(dnsStep{resolver: final}, true)
	}
	dns := obj{"servers": servers, "rules": rules, "final": tags[final], "reverse_mapping": true, "independent_cache": true}
	if p.IPv6 == "ipv4" {
		dns["strategy"] = "ipv4_only"
	}
	return dns
}
