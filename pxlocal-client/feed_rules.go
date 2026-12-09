package main

import (
	"context"
	"net/netip"
	"strings"
)

type feedRuleView struct {
	Key        string `json:"key"`
	Type       string `json:"type"`
	Payload    string `json:"payload"`
	Target     string `json:"target"`
	Action     string `json:"action"` // "proxy", "direct", "reject"
	Supported  bool   `json:"supported"`
	Disabled   bool   `json:"disabled"`
	Overridden bool   `json:"overridden"`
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
		feed, ok := c.feed(c.sourceID())
		return feed, ok && feed.YAML != ""
	case "xray":
		return a.xrayRuleFeed(c)
	}
	return Feed{}, false
}

func (a *app) activeRuleFeedSignature(c Config) string {
	feed, ok := a.activeRuleFeed(c)
	if !ok {
		return ""
	}
	return feed.ID + ":" + feed.clashVersion(c.Engine) + "\x00" + strings.Join(feed.DisabledFeedRules, "\x00")
}

func (a *app) compileEffectiveRules(c Config) rules {
	if c.Engine == "xray" {
		_, _, compiled, _ := a.xrayRuleConfig(c)
		return compiled
	}
	var feedRules []compiledRule
	var feedDefault string
	feed, ok := a.activeRuleFeed(c)
	if ok && feed.YAML != "" {
		if rows, err := a.readClashRules(feed); err == nil {
			feedRules, _, feedDefault, _ = parseClashFeedRules(filterClashFeedRules(rows, c.disabledRulesFor(feed)))
		}
	}
	targets := make(map[string]bool)
	for _, profile := range c.Profiles {
		if profile.Feed == c.sourceID() && !c.profileExcluded(profile) {
			targets[profile.Name], targets[profile.ID] = true, true
		}
	}
	compiled, err := compileRules(c.CustomRules, feedRules, c.RuleFallback, feedDefault, targets)
	if err != nil {
		compiled, _ = compileRules(nil, feedRules, c.RuleFallback, feedDefault)
	}
	compiled.feedID = feed.ID
	return compiled
}

func (a *app) feedRulesView(_ context.Context) (feedRulesResponse, error) {
	cfg, _ := a.routing()

	if cfg.Engine == "mihomo" || cfg.Engine == "singbox" {
		feed := cfg.clashFeed(cfg.Engine)
		resp := feedRulesResponse{
			FeedID:   feed.ID,
			FeedName: feed.Name,
			Source:   "none",
			Rules:    []feedRuleView{},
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
			resp.Rules = setFeedRuleFlags(parseSingboxFeedRules(body), cfg, feed)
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
		resp.Rules = setFeedRuleFlags(views, cfg, feed)
		return resp, nil
	}

	// Built-in HTTPS & Xray
	resp := feedRulesResponse{
		Source:   "none",
		Fallback: "direct",
		Rules:    []feedRuleView{},
	}
	if cfg.Engine == "xray" {
		_, _, _, view := a.xrayRuleConfig(cfg)
		return view, nil
	}
	if feed, ok := a.activeRuleFeed(cfg); ok && feed.YAML != "" {
		resp.FeedID = feed.ID
		resp.FeedName = feed.Name
		if rows, err := a.readClashRules(feed); err == nil {
			_, views, feedDefault, unsupported := parseClashFeedRules(rows)
			resp.Source = "feed"
			resp.FeedDefault = feedDefault
			resp.Unsupported = unsupported
			resp.Rules = setFeedRuleFlags(views, cfg, feed)
			if disabled := cfg.disabledRulesFor(feed); len(disabled) != 0 {
				_, _, resp.FeedDefault, _ = parseClashFeedRules(filterClashFeedRules(rows, disabled))
			}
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
	parsed := parseClashRules(rows, xrayPolicy{}, nil)
	return parsed.compiled, parsed.views, parsed.defaultAction, parsed.unsupported
}

type parsedClashRules struct {
	compiled      []compiledRule
	views         []feedRuleView
	defaultTarget string
	defaultAction string
	unsupported   int
}

func (a *app) xrayRuleConfig(c Config) (xrayNode, xrayPolicy, rules, feedRulesResponse) {
	nodes := a.xrayNodes(c)
	active := selectedXrayNode(c.XrayActive, nodes)
	feed, _ := a.xrayRuleFeed(c)
	policy, rows := a.readXrayPolicy(c, feed, active, nodes)
	targets := make(map[string]bool)
	for name := range policy.proxies {
		if xrayBuiltin(name) == "" {
			targets[name] = true
		}
	}
	for _, node := range nodes {
		targets[node.Name] = true
	}
	dir, hasGeosite, hasGeoip := a.xrayAssets()
	geo := &xrayGeoData{
		dir: dir, assets: xrayGeoAssets{Geosite: hasGeosite, Geoip: hasGeoip},
		entries: make(map[string]map[string][]byte), matches: make(map[string]*xrayGeoMatch),
	}
	original := parseClashRules(rows, policy, geo)
	parsed := original
	if disabled := c.disabledRulesFor(feed); len(disabled) != 0 {
		parsed = parseClashRules(filterClashFeedRules(rows, disabled), policy, geo)
	}
	compiled, err := compileRules(c.CustomRules, parsed.compiled, c.RuleFallback, parsed.defaultAction, targets)
	if err != nil {
		compiled, _ = compileRules(nil, parsed.compiled, c.RuleFallback, parsed.defaultAction)
	}
	compiled.feedTarget = parsed.defaultTarget
	compiled.feedID = feed.ID
	if len(policy.groups) == 0 {
		for _, item := range compiled.custom {
			if item.target != "" {
				policy = standaloneXrayPolicy(active, nodes)
				break
			}
		}
	}
	view := feedRulesResponse{FeedID: feed.ID, FeedName: feed.Name, Source: "none", Fallback: "direct",
		FeedDefault: parsed.defaultAction, Unsupported: original.unsupported, Rules: setFeedRuleFlags(original.views, c, feed)}
	if rows != nil {
		view.Source = "feed"
	}
	switch {
	case c.RuleFallback == "proxy", c.RuleFallback != "direct" && compiled.defaultProxy:
		view.Fallback = "proxy"
	case c.RuleFallback != "direct" && parsed.defaultAction == "reject":
		view.Fallback = "reject"
	}
	return active, policy, compiled, view
}

func parseClashRules(rows []any, policy xrayPolicy, geo *xrayGeoData) parsedClashRules {
	type key struct{ kind, value string }
	var compiled []compiledRule
	views := make([]feedRuleView, 0, len(rows))
	seen := make(map[key]bool)
	feedDefault := ""
	defaultTarget := ""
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
		kind, value, target := clashRuleParts(line)
		if kind == "" || target == "" {
			continue
		}
		if kind == "MATCH" || kind == "FINAL" {
			action, supported := policy.ruleAction(target)
			if !terminal {
				terminal = true
				if supported {
					feedDefault = action
					defaultTarget = target
					if action == "reject" && len(policy.groups) == 0 {
						feedDefault = "direct"
					}
				}
			}
			if !supported {
				unsupported++
			}
			views = append(views, feedRuleView{
				Key:       feedRuleKey(kind, ""),
				Type:      kind,
				Payload:   "未命中规则兜底",
				Target:    target,
				Action:    action,
				Supported: supported,
			})
			continue
		}

		action, targetSupported := policy.ruleAction(target)
		supported := false
		if !terminal && targetSupported {
			if item, ok := compileXrayAwareFeedRule(kind, value, action, geo); ok {
				item.target = target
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
			Key:       feedRuleKey(kind, value),
			Type:      kind,
			Payload:   publicRulePayload(kind, value),
			Target:    target,
			Action:    action,
			Supported: supported,
		})
	}
	return parsedClashRules{compiled, views, defaultTarget, feedDefault, unsupported}
}

func compileXrayAwareFeedRule(kind, value, action string, geo *xrayGeoData) (compiledRule, bool) {
	if geo != nil {
		if reference, ok := xrayGeoReference(kind, value); ok {
			if match := geo.lookup(reference); match != nil {
				field, _, _ := strings.Cut(reference, ":")
				return compiledRule{kind: field, value: reference, action: action, source: "feed", geo: match}, true
			}
		}
	}
	return compileClashFeedRule(kind, value, action)
}

func compileClashFeedRule(kind, value, action string) (compiledRule, bool) {
	switch kind {
	case "DOMAIN", "DOMAIN-SUFFIX":
		host := strings.ToLower(strings.TrimSuffix(value, "."))
		ruleKind := "domain"
		if kind == "DOMAIN-SUFFIX" {
			ruleKind = "domain_suffix"
			host = strings.TrimPrefix(host, "*.")
			host = strings.TrimPrefix(host, ".")
		}
		if _, err := netip.ParseAddr(host); err == nil || !validHost(host) {
			return compiledRule{}, false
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
		for _, field := range singboxOverrideFields {
			for _, item := range singboxStringList(m[field.key]) {
				key := feedRuleKey(field.kind, item)
				kind, _, _ := strings.Cut(key, ",")
				views = append(views, feedRuleView{Key: key, Type: kind, Payload: publicRulePayload(kind, item), Target: target, Action: action, Supported: true})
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
	case []string:
		return v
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
