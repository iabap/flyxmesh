package main

import (
	"context"
	"net/netip"
	"strings"
)

type feedRuleView struct {
	Type      string `json:"type"`
	Payload   string `json:"payload"`
	Target    string `json:"target"`
	Action    string `json:"action"` // "proxy", "direct", "reject"
	Supported bool   `json:"supported"`
}

type feedRulesResponse struct {
	FeedID      string         `json:"feed_id,omitempty"`
	FeedName    string         `json:"feed_name,omitempty"`
	Source      string         `json:"source"`                 // "runtime", "feed", "none"
	Fallback    string         `json:"fallback"`               // effective fallback for https/xray: "direct" or "proxy"
	FeedDefault string         `json:"feed_default,omitempty"` // subscription MATCH/FINAL: "", "direct", "proxy"
	Unsupported int            `json:"unsupported"`
	Rules       []feedRuleView `json:"rules"`
}

func (a *app) readClashRules(feed Feed) ([]any, error) {
	body, err := a.readClashFeed("mihomo", feed)
	if err != nil {
		return nil, err
	}
	config, err := readMihomoYAML(body)
	if err != nil {
		return nil, err
	}
	rows, _ := config["rules"].([]any)
	return rows, nil
}

func (a *app) activeRuleFeed(c Config) (Feed, bool) {
	switch c.Engine {
	case "mihomo", "singbox":
		feed := c.clashFeed(c.Engine)
		return feed, feed.ID != ""
	case "https":
		if p, ok := c.profile(c.Active); ok && p.Feed != "" {
			if feed, ok := c.feed(p.Feed); ok && feed.YAML != "" {
				return feed, true
			}
		}
	case "xray":
		node := selectedXrayNode(c.XrayActive, a.xrayNodes(c))
		if node.Feed != "" {
			if feed, ok := c.feed(node.Feed); ok && feed.YAML != "" {
				return feed, true
			}
		}
	}
	for _, feed := range c.Feeds {
		if feed.YAML != "" {
			return feed, true
		}
	}
	return Feed{}, false
}

func (a *app) activeRuleFeedSignature(c Config) string {
	feed, ok := a.activeRuleFeed(c)
	if !ok {
		return ""
	}
	if c.Engine == "singbox" {
		return feed.ID + ":" + feed.Singbox
	}
	return feed.ID + ":" + feed.YAML
}

func (a *app) compileEffectiveRules(c Config) rules {
	var feedRules []compiledRule
	var feedDefault string
	if feed, ok := a.activeRuleFeed(c); ok && feed.YAML != "" {
		if rows, err := a.readClashRules(feed); err == nil {
			feedRules, _, feedDefault, _ = parseClashFeedRules(rows)
		}
	}
	compiled, err := compileRules(c.CustomRules, feedRules, c.RuleFallback, feedDefault)
	if err != nil {
		fallback, _ := compileRules(nil, feedRules, c.RuleFallback, feedDefault)
		return fallback
	}
	return compiled
}

func (a *app) feedRulesView(ctx context.Context) (feedRulesResponse, error) {
	a.mu.Lock()
	cfg, run, switching := a.cfg, a.run, a.switching
	a.mu.Unlock()

	if cfg.Engine == "mihomo" || cfg.Engine == "singbox" {
		feed := cfg.clashFeed(cfg.Engine)
		resp := feedRulesResponse{
			FeedID:   feed.ID,
			FeedName: feed.Name,
			Source:   "none",
			Rules:    []feedRuleView{},
		}
		if rt, ok := run.(*mihomoRuntime); ok && !switching {
			if rt.ctx != nil {
				var cancel context.CancelFunc
				ctx, cancel = context.WithCancel(ctx)
				stop := context.AfterFunc(rt.ctx, cancel)
				defer cancel()
				defer stop()
			}
			live, err := rt.controller.rules(ctx)
			if err == nil {
				resp.Source = "runtime"
				resp.Rules = make([]feedRuleView, 0, len(live))
				for _, r := range live {
					resp.Rules = append(resp.Rules, feedRuleView{
						Type:      r.Type,
						Payload:   r.Payload,
						Target:    r.Proxy,
						Action:    clashTargetAction(r.Proxy),
						Supported: true,
					})
				}
				return resp, nil
			}
		}
		if feed.ID == "" {
			return resp, nil
		}
		resp.Source = "feed"
		if cfg.Engine == "singbox" {
			body, err := a.readClashFeed("singbox", feed)
			if err != nil {
				return resp, nil
			}
			resp.Rules = parseSingboxFeedRules(body)
			return resp, nil
		}
		rows, err := a.readClashRules(feed)
		if err != nil {
			return resp, nil
		}
		_, views, _, _ := parseClashFeedRules(rows)
		for i := range views {
			views[i].Supported = true
		}
		resp.Rules = views
		return resp, nil
	}

	// Built-in HTTPS & Xray
	resp := feedRulesResponse{
		Source:   "none",
		Fallback: "direct",
		Rules:    []feedRuleView{},
	}
	if feed, ok := a.activeRuleFeed(cfg); ok && feed.YAML != "" {
		resp.FeedID = feed.ID
		resp.FeedName = feed.Name
		if rows, err := a.readClashRules(feed); err == nil {
			_, views, feedDefault, unsupported := parseClashFeedRules(rows)
			resp.Source = "feed"
			resp.FeedDefault = feedDefault
			resp.Unsupported = unsupported
			resp.Rules = views
		}
	}
	switch cfg.RuleFallback {
	case "proxy":
		resp.Fallback = "proxy"
	case "direct":
		resp.Fallback = "direct"
	default:
		if resp.FeedDefault == "proxy" {
			resp.Fallback = "proxy"
		}
	}
	return resp, nil
}

func parseClashFeedRules(rows []any) ([]compiledRule, []feedRuleView, string, int) {
	type key struct{ kind, value string }
	var compiled []compiledRule
	views := make([]feedRuleView, 0, len(rows))
	seen := make(map[key]bool)
	feedDefault := ""
	unsupported := 0
	terminal := false

	for _, row := range rows {
		line, ok := row.(string)
		if !ok {
			continue
		}
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		kind, rest, _ := strings.Cut(line, ",")
		kind = strings.ToUpper(strings.TrimSpace(kind))
		if kind == "" {
			continue
		}
		if kind == "MATCH" || kind == "FINAL" {
			target := strings.TrimSpace(rest)
			if target == "" || strings.Contains(target, ",") {
				continue
			}
			action := clashTargetAction(target)
			if !terminal {
				terminal = true
				if action == "proxy" {
					feedDefault = "proxy"
				} else {
					feedDefault = "direct"
				}
			}
			views = append(views, feedRuleView{
				Type:      kind,
				Payload:   "未命中规则兜底",
				Target:    target,
				Action:    action,
				Supported: true,
			})
			continue
		}

		value, afterValue, _ := strings.Cut(rest, ",")
		target, _, _ := strings.Cut(afterValue, ",")
		value = strings.TrimSpace(value)
		target = strings.TrimSpace(target)
		if target == "" {
			continue
		}
		action := clashTargetAction(target)
		supported := false
		if !terminal {
			if item, ok := compileClashFeedRule(kind, value, action); ok {
				supported = true
				k := key{item.kind, item.value}
				if !seen[k] {
					seen[k] = true
					compiled = append(compiled, item)
				}
			} else if kind == "GEOIP" && strings.EqualFold(value, "LAN") && action == "direct" {
				// Covered by built-in LAN private IP protection on HTTPS and Xray.
				supported = true
			}
		}
		if !supported {
			unsupported++
		}
		views = append(views, feedRuleView{
			Type:      kind,
			Payload:   value,
			Target:    target,
			Action:    action,
			Supported: supported,
		})
	}
	return compiled, views, feedDefault, unsupported
}

func compileClashFeedRule(kind, value, action string) (compiledRule, bool) {
	switch kind {
	case "DOMAIN", "DOMAIN-SUFFIX":
		host := strings.ToLower(strings.TrimSuffix(value, "."))
		if _, err := netip.ParseAddr(host); err == nil || !validHost(host) {
			return compiledRule{}, false
		}
		ruleKind := "domain"
		if kind == "DOMAIN-SUFFIX" {
			ruleKind = "domain_suffix"
			host = strings.TrimPrefix(host, "*.")
			host = strings.TrimPrefix(host, ".")
		}
		return compiledRule{kind: ruleKind, value: host, action: action, source: "feed"}, true
	case "DOMAIN-KEYWORD":
		kw := strings.ToLower(strings.TrimSpace(value))
		if kw == "" || len(kw) > 128 || strings.ContainsAny(kw, " \t\r\n,/") {
			return compiledRule{}, false
		}
		return compiledRule{kind: "domain_keyword", value: kw, action: action, source: "feed"}, true
	case "IP-CIDR", "IP-CIDR6":
		prefix, err := netip.ParsePrefix(value)
		if err == nil && (kind == "IP-CIDR6") == prefix.Addr().Is6() && prefix.Addr().Zone() == "" {
			masked := prefix.Masked()
			return compiledRule{kind: "ip_cidr", value: masked.String(), prefix: masked, action: action, source: "feed"}, true
		}
	}
	return compiledRule{}, false
}

func parseSingboxFeedRules(body []byte) []feedRuleView {
	config, err := readSingboxJSON(body)
	if err != nil {
		return []feedRuleView{}
	}
	route, _ := config["route"].(map[string]any)
	if route == nil {
		return []feedRuleView{}
	}
	rawRules, _ := route["rules"].([]any)
	views := make([]feedRuleView, 0, len(rawRules)+1)
	for _, entry := range rawRules {
		m, ok := entry.(map[string]any)
		if !ok {
			continue
		}
		target := stringField(m, "outbound")
		if act := stringField(m, "action"); act != "" {
			if strings.EqualFold(act, "reject") {
				target = "REJECT"
			} else if target == "" {
				continue // skip sniff / hijack-dns action rules
			}
		}
		if target == "" {
			continue
		}
		action := clashTargetAction(target)
		matched := false
		if priv, ok := m["ip_is_private"].(bool); ok && priv {
			views = append(views, feedRuleView{Type: "IP-PRIVATE", Payload: "LAN / 私有地址", Target: target, Action: action, Supported: true})
			matched = true
		}
		for _, field := range []struct{ key, label string }{
			{"rule_set", "RULE-SET"},
			{"domain", "DOMAIN"},
			{"domain_suffix", "DOMAIN-SUFFIX"},
			{"domain_keyword", "DOMAIN-KEYWORD"},
			{"ip_cidr", "IP-CIDR"},
			{"geosite", "GEOSITE"},
			{"geoip", "GEOIP"},
			{"protocol", "PROTOCOL"},
		} {
			for _, item := range singboxStringList(m[field.key]) {
				views = append(views, feedRuleView{Type: field.label, Payload: item, Target: target, Action: action, Supported: true})
				matched = true
			}
		}
		if !matched {
			views = append(views, feedRuleView{Type: "RULE", Payload: "复合条件", Target: target, Action: action, Supported: true})
		}
	}
	if final := stringField(route, "final"); final != "" {
		views = append(views, feedRuleView{
			Type:      "FINAL",
			Payload:   "未命中规则兜底",
			Target:    final,
			Action:    clashTargetAction(final),
			Supported: true,
		})
	}
	return views
}

func singboxStringList(value any) []string {
	switch v := value.(type) {
	case string:
		if v != "" {
			return []string{v}
		}
	case []any:
		out := make([]string, 0, len(v))
		for _, item := range v {
			if s, ok := item.(string); ok && s != "" {
				out = append(out, s)
			}
		}
		return out
	}
	return nil
}

func clashTargetAction(target string) string {
	switch {
	case clashReject(target):
		return "reject"
	case clashDirect(target):
		return "direct"
	default:
		return "proxy"
	}
}

func clashDirect(target string) bool {
	return strings.EqualFold(target, "DIRECT") || target == "直连" || target == "全球直连"
}

func clashReject(target string) bool {
	upper := strings.ToUpper(strings.TrimSpace(target))
	return strings.HasPrefix(upper, "REJECT") || upper == "BLOCK" || target == "拒绝" || target == "广告拦截"
}
