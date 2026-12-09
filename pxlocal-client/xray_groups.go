package main

import (
	"errors"
	"slices"
	"strings"
)

type xrayProxyView struct {
	Type   string   `json:"type"`
	Now    string   `json:"now,omitempty"`
	All    []string `json:"all,omitempty"`
	NodeID string   `json:"node_id,omitempty"`
}

type xrayPolicy struct {
	proxies map[string]xrayProxyView
	nodes   map[string]xrayNode
	groups  []string
	main    string
}

func (a *app) xrayRuleFeed(c Config) (Feed, bool) {
	feed, ok := c.feed(c.sourceID())
	return feed, ok && feed.YAML != ""
}

func (a *app) xrayPolicyGroups(c Config) (map[string]xrayProxyView, []xrayNode) {
	nodes := a.xrayNodes(c)
	active := selectedXrayNode(c.XrayActive, nodes)
	feed, _ := a.xrayRuleFeed(c)
	policy, _ := a.readXrayPolicy(c, feed, active, nodes)
	if policy.proxies == nil {
		policy.proxies = make(map[string]xrayProxyView)
	}
	return policy.proxies, nodes
}

func (a *app) readXrayPolicy(c Config, feed Feed, active xrayNode, nodes []xrayNode) (xrayPolicy, []any) {
	if feed.YAML == "" {
		return xrayPolicy{}, nil
	}
	body, err := a.readClashFeed("mihomo", feed)
	if err != nil {
		return xrayPolicy{}, nil
	}
	config, err := readMihomoYAML(body)
	if err != nil {
		return xrayPolicy{}, nil
	}
	filterMihomoNodes(config, feed.ExcludeKeywords)
	groups, _ := config["proxy-groups"].([]any)
	rows, _ := config["rules"].([]any)
	if rows == nil {
		rows = []any{}
	}
	return buildXrayPolicy(c, active, nodes, groups, clashProxies(config)), rows
}

func xrayBuiltin(name string) string {
	switch strings.ToUpper(name) {
	case "DIRECT", "PASS", "COMPATIBLE":
		return "DIRECT"
	case "REJECT", "REJECT-DROP":
		return "REJECT"
	}
	return ""
}

func buildXrayPolicy(c Config, active xrayNode, nodes []xrayNode, rows []any, proxies []clashProxyDescriptor) xrayPolicy {
	policy := xrayPolicy{proxies: make(map[string]xrayProxyView), nodes: make(map[string]xrayNode)}
	for _, node := range nodes {
		_, exists := policy.nodes[node.Name]
		if !exists || node.ID == active.ID {
			policy.nodes[node.Name] = node
		}
	}
	for _, row := range rows {
		raw, _ := row.(map[string]any)
		name := stringField(raw, "name")
		kind := clashGroupType(stringField(raw, "type"))
		switch kind {
		case "Selector", "URLTest", "Fallback", "LoadBalance":
		default:
			continue
		}
		if !validPolicyName(name) || xrayBuiltin(name) != "" || policy.proxies[name].Type != "" {
			continue
		}
		policy.groups = append(policy.groups, name)
		members := clashGroupMembers(raw, proxies)
		policy.proxies[name] = xrayProxyView{Type: kind, All: members, Now: groupCurrent(raw, members, "")}
	}

	// Walk backwards from terminal members. This removes empty references and
	// cycles that cannot reach any real node or built-in outbound.
	parents := make(map[string][]string)
	live := make(map[string]bool)
	var queue []string
	markLive := func(name string) {
		if !live[name] {
			live[name] = true
			queue = append(queue, name)
		}
	}
	for _, name := range policy.groups {
		for _, member := range policy.proxies[name].All {
			if policy.proxies[member].Type != "" {
				if member != name {
					parents[member] = append(parents[member], name)
				}
			} else if xrayBuiltin(member) != "" || policy.nodes[member].ID != "" {
				markLive(name)
			}
		}
	}
	for i := 0; i < len(queue); i++ {
		for _, parent := range parents[queue[i]] {
			markLive(parent)
		}
	}
	policy.groups = slices.DeleteFunc(policy.groups, func(name string) bool {
		if !live[name] {
			// A group name shadows a same-named node, even when the group is empty.
			delete(policy.nodes, name)
			return true
		}
		return false
	})
	for name := range policy.proxies {
		if !live[name] {
			delete(policy.proxies, name)
		}
	}
	for _, name := range policy.groups {
		group := policy.proxies[name]
		seen := make(map[string]bool)
		members := group.All[:0]
		for _, member := range group.All {
			if builtin := xrayBuiltin(member); builtin != "" {
				member = builtin
			}
			if member == name || seen[member] || !live[member] && xrayBuiltin(member) == "" && policy.nodes[member].ID == "" {
				continue
			}
			seen[member] = true
			members = append(members, member)
		}
		group.All = members
		policy.proxies[name] = group
	}
	if len(policy.groups) == 0 {
		return xrayPolicy{proxies: policy.proxies}
	}
	policy.main = policy.mainGroup()
	for _, name := range policy.groups {
		group := policy.proxies[name]
		if !slices.Contains(group.All, group.Now) {
			group.Now = group.All[0]
		}
		if group.Type == "Selector" {
			if preference := c.XrayGroups[name]; slices.Contains(group.All, preference) {
				group.Now = preference
			} else if name == policy.main && policy.nodes[active.Name].ID == active.ID &&
				active.ID != "" && slices.Contains(group.All, active.Name) && !live[active.Name] {
				group.Now = active.Name
			}
		}
		policy.proxies[name] = group
	}
	policy.proxies["DIRECT"] = xrayProxyView{Type: "Direct"}
	policy.proxies["REJECT"] = xrayProxyView{Type: "Reject"}
	for name, node := range policy.nodes {
		if _, exists := policy.proxies[name]; !exists && xrayBuiltin(name) == "" {
			policy.proxies[name] = xrayProxyView{Type: node.Protocol, NodeID: node.ID}
		}
	}
	for _, name := range policy.groups {
		group := policy.proxies[name]
		if group.Type != "Selector" {
			if candidates := policy.candidates(name); len(candidates) != 0 {
				group.Now = candidates[0].chain[1]
				policy.proxies[name] = group
			}
		}
	}
	return policy
}

func (p xrayPolicy) mainGroup() string {
	best, rank := p.groups[0], len(primaryGroupNames)+1
	for _, name := range p.groups {
		if candidate := primaryGroupRank(name); p.proxies[name].Type == "Selector" && candidate < rank {
			best, rank = name, candidate
		}
	}
	return best
}

func (a *app) selectXrayGroup(c *Config, group, member string) error {
	if c.Engine != "xray" {
		return errors.New("请先切换至 Xray 内核")
	}
	nodes := a.xrayNodes(*c)
	active := selectedXrayNode(c.XrayActive, nodes)
	feed, _ := a.xrayRuleFeed(*c)
	policy, _ := a.readXrayPolicy(*c, feed, active, nodes)
	view := policy.proxies[group]
	if view.Type != "Selector" || !slices.Contains(view.All, member) {
		return errors.New("未找到可手动切换的 Xray 策略组或成员")
	}
	c.setGroupSelection(group, member)
	if nodeID := policy.proxies[member].NodeID; group == policy.main && nodeID != "" {
		c.XrayActive = nodeID
	}
	return nil
}

func (a *app) selectXrayNode(c *Config, id string) error {
	nodes := a.xrayNodes(*c)
	node := selectedXrayNode(id, nodes)
	if id == "" || node.ID != id {
		return errors.New("未找到 Xray 节点")
	}
	c.XrayActive = id
	feed, _ := a.xrayRuleFeed(*c)
	policy, _ := a.readXrayPolicy(*c, feed, node, nodes)
	main := policy.proxies[policy.main]
	if main.Type == "Selector" && policy.proxies[node.Name].NodeID == id && slices.Contains(main.All, node.Name) {
		c.setGroupSelection(policy.main, node.Name)
	}
	return nil
}
