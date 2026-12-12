package main

import (
	"maps"
	"net/netip"
	"slices"
	"strings"
)

type xrayTarget struct {
	tag      string
	balancer bool
	chain    []string
	node     xrayNode
}

func (t xrayTarget) action() string {
	switch t.tag {
	case "direct", "reject":
		return t.tag
	}
	return "proxy"
}

func xrayNodeTag(node xrayNode) string {
	// Xray matches selector prefixes. Fixed-length tags avoid overlaps.
	return "node-" + feedID("xray-node:", node.ID)
}

func (p xrayPolicy) candidates(group string) []xrayTarget {
	seen := make(map[string]bool)
	seenNodes := make(map[string]bool)
	var candidates []xrayTarget
	var visit func(string, []string)
	visit = func(name string, path []string) {
		if seen[name] || len(path) >= 128 {
			return
		}
		seen[name] = true
		path = append(path, name)
		view := p.proxies[name]
		switch {
		case view.Type == "Selector":
			visit(view.Now, path)
		case len(view.All) != 0:
			for _, member := range view.All {
				visit(member, path)
			}
		case view.NodeID != "" && !seenNodes[view.NodeID]:
			node := p.nodes[name]
			seenNodes[node.ID] = true
			candidates = append(candidates, xrayTarget{tag: xrayNodeTag(node), chain: slices.Clone(path), node: node})
		}
	}
	visit(group, nil)
	return candidates
}

type xrayRouting struct {
	policy    xrayPolicy
	compiled  rules
	balancers []map[string]any
	subjects  []string
	automatic map[string]xrayTarget
	outbounds []map[string]any
	fallback  xrayTarget
}

func standaloneXrayPolicy(active xrayNode, nodes []xrayNode) xrayPolicy {
	policy := xrayPolicy{main: active.Name, nodes: make(map[string]xrayNode), proxies: make(map[string]xrayProxyView)}
	for _, node := range nodes {
		if policy.nodes[node.Name].ID == "" || node.ID == active.ID {
			policy.nodes[node.Name] = node
			policy.proxies[node.Name] = xrayProxyView{Type: node.Protocol, NodeID: node.ID}
		}
	}
	return policy
}

func (p xrayPolicy) targetName(name string) string {
	if _, ok := p.proxies[name]; ok {
		return name
	}
	if builtin := xrayBuiltin(name); builtin != "" {
		return builtin
	}
	if strings.EqualFold(name, "proxy") {
		return p.main
	}
	switch clashTargetAction(name) {
	case "direct":
		return "DIRECT"
	case "reject":
		return "REJECT"
	}
	return ""
}

func (p xrayPolicy) ruleAction(name string) (string, bool) {
	if len(p.groups) == 0 {
		return clashTargetAction(name), true
	}
	switch p.targetName(name) {
	case "DIRECT":
		return "direct", true
	case "REJECT":
		return "reject", true
	case "":
		return clashTargetAction(name), false
	default:
		return "proxy", true
	}
}

func newXrayRouting(c Config, p xrayPolicy, compiled rules) *xrayRouting {
	r := &xrayRouting{policy: p, compiled: compiled, automatic: make(map[string]xrayTarget)}
	referenced := make(map[string]bool)
	addNode := func(name string) {
		if p.proxies[name].NodeID == "" || referenced[name] {
			return
		}
		referenced[name] = true
		node := p.nodes[name]
		r.outbounds = append(r.outbounds, xrayTaggedOutbound(node))
	}
	observed := make(map[string]bool)
	for _, group := range p.groups {
		view := p.proxies[group]
		for _, member := range view.All {
			addNode(member)
		}
		if view.Type == "Selector" {
			continue
		}
		nodes := p.candidates(group)
		if len(nodes) == 0 {
			continue
		}
		target := nodes[0]
		if len(nodes) >= 2 {
			var selectors []string
			for _, candidate := range nodes {
				selectors = append(selectors, candidate.tag)
				if !observed[candidate.tag] {
					r.subjects = append(r.subjects, candidate.tag)
					observed[candidate.tag] = true
				}
			}
			strategy := "leastPing"
			if view.Type == "LoadBalance" {
				strategy = "roundRobin"
			}
			target.tag, target.balancer = "bal-"+feedID("xray-group:", group), true
			r.balancers = append(r.balancers, map[string]any{
				"tag": target.tag, "selector": selectors, "fallbackTag": nodes[0].tag,
				"strategy": map[string]any{"type": strategy},
			})
		}
		r.automatic[group] = target
	}
	for _, list := range [][]compiledRule{compiled.custom, compiled.feed} {
		for _, rule := range list {
			addNode(p.targetName(rule.target))
		}
	}
	addNode(p.targetName(compiled.feedTarget))
	addNode(p.main)
	r.fallback = r.resolve("DIRECT")
	switch c.RuleFallback {
	case "proxy":
		r.fallback = r.resolve(p.main)
	case "direct":
	default:
		if compiled.feedTarget != "" {
			if name := p.targetName(compiled.feedTarget); name != "" {
				r.fallback = r.resolve(name)
			} else if compiled.defaultAction == "proxy" {
				r.fallback = r.resolve(p.main)
			}
		}
	}
	return r
}

func (r *xrayRouting) resolve(name string) xrayTarget {
	seen := make(map[string]bool)
	var visit func(string, []string) xrayTarget
	visit = func(name string, path []string) xrayTarget {
		if seen[name] || len(path) >= 128 {
			return xrayTarget{}
		}
		seen[name] = true
		path = append(path, name)
		switch name {
		case "DIRECT", "REJECT":
			return xrayTarget{tag: strings.ToLower(name), chain: slices.Clone(path)}
		}
		view := r.policy.proxies[name]
		if view.NodeID != "" {
			node := r.policy.nodes[name]
			return xrayTarget{tag: xrayNodeTag(node), chain: slices.Clone(path), node: node}
		}
		if automatic := r.automatic[name]; automatic.tag != "" {
			automatic.chain = append(slices.Clone(path[:len(path)-1]), automatic.chain...)
			return automatic
		}
		if view.Now != "" {
			if target := visit(view.Now, path); target.tag != "" {
				return target
			}
			for _, member := range view.All {
				if target := visit(member, path); target.tag != "" {
					return target
				}
			}
		}
		return xrayTarget{}
	}
	if target := visit(name, nil); target.tag != "" {
		return target
	}
	return xrayTarget{tag: "direct", chain: []string{"DIRECT"}}
}

func (r *xrayRouting) ruleTarget(item compiledRule) xrayTarget {
	if item.source == "feed" {
		if name := r.policy.targetName(item.target); name != "" {
			return r.resolve(name)
		}
	}
	if item.action == "proxy" {
		if item.source == "custom" && item.target != "" && r.policy.proxies[item.target].Type != "" {
			return r.resolve(item.target)
		}
		return r.resolve(r.policy.main)
	}
	return r.resolve(strings.ToUpper(item.action))
}

func (r *xrayRouting) siteRoute(c Config, host string, addresses []netip.Addr) siteRoute {
	lan := rules{}.decision("rule", host, addresses)
	if lan.Private.IsValid() || lan.Rule == "局域网保护" {
		return localSiteRoute(lan, "", "")
	}
	for _, list := range [][]compiledRule{r.compiled.custom, r.compiled.feed} {
		for _, item := range list {
			if item.matches(host, addresses) {
				route := xraySiteRoute(c, r.ruleTarget(item), item.label())
				route.RuleType, route.RuleValue, route.RuleLayer = item.kind, item.value, item.source
				route.RuleID = item.id
				if item.source == "feed" {
					route.RuleFeedID = r.compiled.feedID
				}
				return route
			}
		}
	}
	label := "未命中默认策略"
	if (c.RuleFallback == "" || c.RuleFallback == "auto") && r.compiled.feedTarget != "" {
		label = "订阅兜底 · " + r.compiled.feedTarget
	}
	return xraySiteRoute(c, r.fallback, label)
}

func xraySiteRoute(c Config, target xrayTarget, label string) siteRoute {
	attribution := "local"
	if target.balancer {
		attribution = "inferred"
	}
	result := siteRoute{Chain: target.chain, Rule: label, Mode: target.action(), Attribution: attribution}
	if len(target.chain) != 0 {
		result.ExitNode = target.chain[len(target.chain)-1]
	}
	if result.Mode == "proxy" {
		result.Source = siteSource(c, target.node.Feed)
	}
	return result
}

func xrayTaggedOutbound(node xrayNode) map[string]any {
	outbound := cloneXrayConfigValue(node.outbound).(map[string]any)
	outbound["tag"] = xrayNodeTag(node)
	return outbound
}

func cloneXrayConfigValue(value any) any {
	switch v := value.(type) {
	case map[string]any:
		clone := make(map[string]any, len(v))
		for key, item := range v {
			clone[key] = cloneXrayConfigValue(item)
		}
		return clone
	case []any:
		clone := make([]any, len(v))
		for i, item := range v {
			clone[i] = cloneXrayConfigValue(item)
		}
		return clone
	case []map[string]string:
		clone := make([]map[string]string, len(v))
		for i, item := range v {
			clone[i] = maps.Clone(item)
		}
		return clone
	case []string:
		return slices.Clone(v)
	default:
		return v
	}
}
