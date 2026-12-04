package main

import (
	"errors"
	"net/netip"
	"strings"
)

type feedRuleImport struct {
	Proxy    int    `json:"imported_proxy"`
	Direct   int    `json:"imported_direct"`
	Skipped  int    `json:"skipped"`
	Fallback string `json:"fallback"`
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

func (a *app) clashRuleFeeds(c Config) []string {
	var ids []string
	for _, feed := range c.Feeds {
		if feed.YAML != "" {
			if rows, err := a.readClashRules(feed); err == nil && len(rows) > 0 {
				ids = append(ids, feed.ID)
			}
		}
	}
	return ids
}

func (a *app) importFeedRules(id string) (feedRuleImport, error) {
	var result feedRuleImport
	err := a.update(func(c *Config) error {
		feed, ok := c.feed(id)
		if !ok || feed.YAML == "" {
			return errors.New("此订阅没有已缓存的 Clash YAML 配置")
		}
		rows, err := a.readClashRules(feed)
		if err != nil {
			return err
		}
		var source RuleText
		source, result, err = extractClashRules(rows)
		if err == nil {
			c.Rules = source
		}
		return err
	})
	return result, err
}

func extractClashRules(rows []any) (RuleText, feedRuleImport, error) {
	result := feedRuleImport{Fallback: "direct"}
	var proxy, direct []string
	seen := make(map[string]bool)
	terminal := false
	for _, row := range rows {
		line, _ := row.(string)
		kind, rest, _ := strings.Cut(line, ",")
		kind = strings.ToUpper(strings.TrimSpace(kind))
		if terminal {
			result.Skipped++
			continue
		}
		if kind == "MATCH" || kind == "FINAL" {
			target := strings.TrimSpace(rest)
			if target == "" || strings.Contains(target, ",") {
				result.Skipped++
				continue
			}
			terminal = true
			if !clashDirect(target) && !clashReject(target) {
				result.Fallback = "proxy"
			}
			continue
		}
		value, rest, _ := strings.Cut(rest, ",")
		target, _, _ := strings.Cut(rest, ",")
		target = strings.TrimSpace(target)
		match := clashRuleMatch(kind, strings.TrimSpace(value))
		if match == "" || target == "" || clashReject(target) || seen[match] {
			result.Skipped++
			continue
		}
		seen[match] = true
		if clashDirect(target) {
			direct = append(direct, match)
		} else {
			proxy = append(proxy, match)
		}
	}
	if len(proxy)+len(direct) == 0 && !terminal {
		return RuleText{}, result, errors.New("订阅没有可导入的规则或 MATCH / FINAL，现有规则未更改")
	}
	result.Proxy, result.Direct = len(proxy), len(direct)
	return RuleText{Proxy: strings.Join(proxy, "\n"), Direct: strings.Join(direct, "\n"), Fallback: result.Fallback}, result, nil
}

func clashDirect(target string) bool {
	return strings.EqualFold(target, "DIRECT") || target == "直连"
}

func clashReject(target string) bool {
	return strings.HasPrefix(strings.ToUpper(target), "REJECT") || target == "拒绝"
}

func clashRuleMatch(kind, value string) string {
	switch kind {
	case "DOMAIN", "DOMAIN-SUFFIX":
		host := strings.ToLower(strings.TrimSuffix(value, "."))
		if _, err := netip.ParseAddr(host); err == nil || !validHost(host) {
			return ""
		}
		if kind == "DOMAIN-SUFFIX" {
			return "*." + host
		}
		return host
	case "IP-CIDR", "IP-CIDR6":
		prefix, err := netip.ParsePrefix(value)
		if err == nil && (kind == "IP-CIDR6") == prefix.Addr().Is6() {
			return prefix.Masked().String()
		}
	}
	return ""
}
