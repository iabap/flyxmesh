package main

import (
	"errors"
	"maps"
	"slices"
	"strings"
	"unicode"
)

func canonicalFeedRuleType(kind string) string {
	kind = strings.ToUpper(strings.ReplaceAll(strings.TrimSpace(kind), "_", "-"))
	switch kind {
	case "DOMAINSUFFIX":
		return "DOMAIN-SUFFIX"
	case "DOMAINKEYWORD":
		return "DOMAIN-KEYWORD"
	case "IPCIDR":
		return "IP-CIDR"
	case "IPCIDR6":
		return "IP-CIDR6"
	case "PROCESSNAME":
		return "PROCESS-NAME"
	case "RULESET":
		return "RULE-SET"
	default:
		return kind
	}
}

func feedRuleKey(kind, value string) string {
	kind = canonicalFeedRuleType(kind)
	value = strings.TrimSpace(value)
	if kind == "MATCH" || kind == "FINAL" {
		return kind + ","
	}
	if rule := (CustomRule{Type: kind, Value: value, Action: "proxy"}); rule.normalize() == nil {
		value = rule.Value
		kind = clashRuleTypeName(rule.Type, value)
	}
	return kind + "," + value
}

func parseFeedRuleKey(raw string) (string, error) {
	kind, value, found := strings.Cut(strings.TrimSpace(raw), ",")
	kind = canonicalFeedRuleType(kind)
	if !found || kind == "" || len(raw) > 4096 || strings.ContainsFunc(raw, unicode.IsControl) ||
		strings.ContainsFunc(kind, func(char rune) bool { return (char < 'A' || char > 'Z') && (char < '0' || char > '9') && char != '-' }) ||
		(strings.TrimSpace(value) == "" && kind != "MATCH" && kind != "FINAL") {
		return "", errors.New("订阅规则标识无效")
	}
	return feedRuleKey(kind, value), nil
}

func normalizeDisabledFeedRules(values []string) ([]string, error) {
	var normalized []string
	seen := make(map[string]bool, len(values))
	for _, value := range values {
		key, err := parseFeedRuleKey(value)
		if err != nil {
			return nil, err
		}
		if !seen[key] {
			normalized = append(normalized, key)
			seen[key] = true
		}
	}
	slices.Sort(normalized)
	return normalized, nil
}

func (c Config) disabledRulesFor(feed Feed) map[string]bool {
	result := make(map[string]bool, len(c.DisabledFeedRules)+len(feed.DisabledFeedRules))
	for _, keys := range [][]string{c.DisabledFeedRules, feed.DisabledFeedRules} {
		for _, raw := range keys {
			if key, err := parseFeedRuleKey(raw); err == nil {
				result[key] = true
			}
		}
	}
	return result
}

func clashRuleParts(line string) (kind, value, target string) {
	fields := clashRuleFields(line)
	kind = canonicalFeedRuleType(fields[0])
	if kind == "MATCH" || kind == "FINAL" {
		if len(fields) == 2 {
			target = strings.TrimSpace(fields[1])
		}
		return kind, "", target
	}
	if len(fields) >= 3 {
		return kind, strings.TrimSpace(fields[1]), strings.TrimSpace(fields[2])
	}
	return kind, "", ""
}

func clashRuleFields(line string) []string {
	kind, _, _ := strings.Cut(line, ",")
	switch canonicalFeedRuleType(kind) {
	case "AND", "OR", "NOT", "SUB-RULE":
	default:
		return strings.Split(line, ",")
	}
	var fields []string
	start, depth := 0, 0
	for i, char := range line {
		switch char {
		case '(':
			depth++
		case ')':
			depth--
		case ',':
			if depth == 0 {
				fields = append(fields, line[start:i])
				start = i + 1
			}
		}
	}
	return append(fields, line[start:])
}

func filterClashFeedRules(rows []any, disabled map[string]bool) []any {
	return slices.DeleteFunc(slices.Clone(rows), func(row any) bool {
		line, _ := row.(string)
		kind, value, _ := clashRuleParts(line)
		return disabled[feedRuleKey(kind, value)]
	})
}

func replaceExcludedClashTargets(rows []any, excluded map[string]bool, fallback string) {
	if len(excluded) == 0 {
		return
	}
	for i, row := range rows {
		line, _ := row.(string)
		kind, value, target := clashRuleParts(line)
		if !excluded[target] {
			continue
		}
		fields := clashRuleFields(line)
		if kind == "MATCH" || kind == "FINAL" {
			rows[i] = kind + "," + fallback
		} else {
			rows[i] = strings.Join(append([]string{kind, value, fallback}, fields[3:]...), ",")
		}
	}
}

var singboxOverrideFields = []struct{ key, kind string }{
	{"domain", "DOMAIN"}, {"domain_suffix", "DOMAIN-SUFFIX"}, {"domain_keyword", "DOMAIN-KEYWORD"},
	{"ip_cidr", "IP-CIDR"}, {"process_name", "PROCESS-NAME"},
	{"rule_set", "RULE-SET"}, {"geosite", "GEOSITE"}, {"geoip", "GEOIP"}, {"protocol", "PROTOCOL"},
}

func filterSingboxRules(rows []any, disabled, excluded map[string]bool, fallback string) []any {
	if len(disabled) == 0 && len(excluded) == 0 {
		return rows
	}
	result := make([]any, 0, len(rows))
	for _, value := range rows {
		entry, ok := value.(map[string]any)
		if !ok {
			result = append(result, value)
			continue
		}
		entry = maps.Clone(entry)
		removed := false
		for _, field := range singboxOverrideFields {
			values := slices.Clone(singboxStringList(entry[field.key]))
			remaining := slices.DeleteFunc(values, func(value string) bool {
				return disabled[feedRuleKey(field.kind, value)]
			})
			if len(values) == len(remaining) {
				continue
			}
			removed = true
			if len(remaining) == 0 {
				delete(entry, field.key)
			} else {
				entry[field.key] = remaining
			}
		}
		if entry["ip_is_private"] == true && disabled[feedRuleKey("IP-PRIVATE", "LAN / 私有地址")] {
			delete(entry, "ip_is_private")
			removed = true
		}
		if children, ok := entry["rules"].([]any); ok {
			remaining := filterSingboxRules(children, disabled, excluded, fallback)
			if len(remaining) == 0 && len(children) > 0 {
				delete(entry, "rules")
				removed = true
			} else {
				entry["rules"] = remaining
			}
		}
		if removed && !singboxHasMatch(entry) {
			continue
		}
		if excluded[stringField(entry, "outbound")] {
			entry["outbound"] = fallback
		}
		if disabled[feedRuleKey("RULE", "复合条件")] {
			if _, logical := entry["rules"]; logical {
				continue
			}
		}
		result = append(result, entry)
	}
	return result
}

func singboxHasMatch(rule map[string]any) bool {
	for key, value := range rule {
		switch key {
		case "type", "mode", "invert", "action", "outbound", "method", "no_drop",
			"server", "strategy", "timeout", "disable_cache", "rewrite_ttl", "client_subnet",
			"override_address", "override_port", "network_strategy", "network_type", "fallback_network_type",
			"fallback_delay", "udp_disable_domain_unmapping", "udp_connect", "udp_timeout", "tls_fragment",
			"tls_fragment_fallback_delay", "tls_record_fragment", "sniffer":
			continue
		}
		switch match := value.(type) {
		case nil:
			continue
		case string:
			if match == "" {
				continue
			}
		case []any:
			if len(match) == 0 {
				continue
			}
		case []string:
			if len(match) == 0 {
				continue
			}
		}
		return true
	}
	return false
}

func setFeedRuleFlags(views []feedRuleView, c Config, feed Feed) []feedRuleView {
	disabled := c.disabledRulesFor(feed)
	custom := make(map[string]bool)
	for _, item := range c.CustomRules {
		if item.Enabled && item.normalize() == nil {
			custom[feedRuleKey(clashRuleTypeName(item.Type, item.Value), item.Value)] = true
		}
	}
	for i := range views {
		row := &views[i]
		if row.Key == "" {
			row.Key = feedRuleKey(row.Type, row.Payload)
		}
		row.Disabled, row.Overridden = disabled[row.Key], custom[row.Key]
	}
	return views
}
