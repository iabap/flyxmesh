package main

import (
	"fmt"
	"regexp"
	"slices"
	"strings"
)

func splitExcludeKeywords(text string) []string {
	var values []string
	start, inPattern, escaped := 0, false, false
	for index, char := range text {
		switch {
		case char == '\n' || char == '\r':
			values = append(values, text[start:index])
			start, inPattern, escaped = index+1, false, false
		case inPattern && escaped:
			escaped = false
		case inPattern && char == '\\':
			escaped = true
		case char == '/' && inPattern:
			inPattern = false
		case char == '/' && strings.TrimSpace(text[start:index]) == "":
			inPattern = true
		case !inPattern && char == ',':
			values = append(values, text[start:index])
			start = index + 1
		case !inPattern && char == '，':
			values = append(values, text[start:index])
			start = index + len("，")
		}
	}
	return append(values, text[start:])
}

func excludeRegexp(pattern string) bool {
	return len(pattern) > 2 && strings.HasPrefix(pattern, "/") && strings.HasSuffix(pattern, "/")
}

func normalizeExcludeKeywords(values []string) ([]string, error) {
	var result []string
	for _, value := range values {
		value = strings.TrimSpace(value)
		if value == "" || slices.Contains(result, value) {
			continue
		}
		if excludeRegexp(value) {
			if _, err := regexp.Compile("(?i)" + value[1:len(value)-1]); err != nil {
				return nil, fmt.Errorf("节点过滤正则表达式无效：%s（%w）", value, err)
			}
		}
		result = append(result, value)
	}
	return result, nil
}

type excludeKeywords struct {
	literals []string
	regexps  []*regexp.Regexp
}

func compileExcludeKeywords(patterns []string) excludeKeywords {
	var result excludeKeywords
	for _, pattern := range patterns {
		pattern = strings.TrimSpace(pattern)
		if excludeRegexp(pattern) {
			if re, err := regexp.Compile("(?i)" + pattern[1:len(pattern)-1]); err == nil {
				result.regexps = append(result.regexps, re)
			}
		} else if pattern != "" {
			result.literals = append(result.literals, strings.ToLower(pattern))
		}
	}
	return result
}

func protectedProxyName(name string) bool {
	switch strings.ToUpper(name) {
	case "DIRECT", "REJECT", "REJECT-DROP", "COMPATIBLE", "PASS":
		return true
	}
	return false
}

func (patterns excludeKeywords) matches(name string) bool {
	if protectedProxyName(name) {
		return false
	}
	lower := strings.ToLower(name)
	return slices.ContainsFunc(patterns.literals, func(pattern string) bool {
		return strings.Contains(lower, pattern)
	}) || matchesClashPattern(name, patterns.regexps)
}

func matchesExcludeKeyword(name string, patterns []string) bool {
	return compileExcludeKeywords(patterns).matches(name)
}

func (c Config) profileExcluded(profile Profile) bool {
	feed, _ := c.feed(profile.Feed)
	return matchesExcludeKeyword(profile.Name, feed.ExcludeKeywords)
}

func (a *app) filteredNodeCounts(c Config) map[string]int {
	result := make(map[string]int)
	for _, feed := range c.Feeds {
		if len(feed.ExcludeKeywords) == 0 {
			continue
		}
		switch c.Engine {
		case "https":
			filter := compileExcludeKeywords(feed.ExcludeKeywords)
			for _, profile := range c.Profiles {
				if profile.Feed == feed.ID && filter.matches(profile.Name) {
					result[feed.ID]++
				}
			}
		case "xray":
			visible := a.readXrayNodes(feed)
			unfiltered := feed
			unfiltered.ExcludeKeywords = nil
			result[feed.ID] = len(a.readXrayNodes(unfiltered)) - len(visible)
		default:
			engine := c.Engine
			if engine == "singbox" && feed.Singbox == "" {
				engine = "mihomo"
			}
			body, err := a.readClashFeed(engine, feed)
			if err != nil {
				continue
			}
			if engine == "mihomo" {
				if config, err := readMihomoYAML(body); err == nil {
					result[feed.ID] = len(filterMihomoNodes(config, feed.ExcludeKeywords))
				}
			} else if config, err := readSingboxJSON(body); err == nil {
				result[feed.ID] = len(filterSingboxNodes(config, feed.ExcludeKeywords))
			}
		}
	}
	return result
}

func filterMihomoNodes(config map[string]any, patterns []string) map[string]bool {
	if len(patterns) == 0 {
		return nil
	}
	filter := compileExcludeKeywords(patterns)
	groups, _ := config["proxy-groups"].([]any)
	groupNames := namedEntries(config, "name", "proxy-groups")
	excluded := make(map[string]bool)
	proxies, _ := config["proxies"].([]any)
	if proxies != nil {
		proxies = slices.DeleteFunc(proxies, func(value any) bool {
			proxy, _ := value.(map[string]any)
			name := stringField(proxy, "name")
			if name == "" || groupNames[name] || !filter.matches(name) {
				return false
			}
			excluded[name] = true
			return true
		})
		config["proxies"] = proxies
	}
	available := clashProxies(config)
	providers, _ := config["proxy-providers"].(map[string]any)
	filterMihomoProviders(providers, filter, groupNames, excluded)
	for _, value := range groups {
		group, ok := value.(map[string]any)
		if !ok {
			continue
		}
		members := singboxStringList(group["proxies"])
		remaining := slices.DeleteFunc(members, func(name string) bool { return excluded[name] })
		if len(remaining) != 0 {
			group["proxies"] = remaining
		} else {
			delete(group, "proxies")
			usesProviders := clashHasProviderMembers(group, providers)
			if len(clashGroupMembers(group, available)) == 0 && !usesProviders {
				group["proxies"] = []string{"DIRECT"}
			}
		}
	}
	for _, value := range proxies {
		proxy, _ := value.(map[string]any)
		if excluded[stringField(proxy, "dialer-proxy")] {
			proxy["dialer-proxy"] = "DIRECT"
		}
	}
	return excluded
}

func filterMihomoProviders(providers map[string]any, filter excludeKeywords, groups, excluded map[string]bool) {
	for _, item := range providers {
		provider, _ := item.(map[string]any)
		if payload, ok := provider["payload"].([]any); ok {
			provider["payload"] = slices.DeleteFunc(payload, func(value any) bool {
				proxy, _ := value.(map[string]any)
				name := stringField(proxy, "name")
				if name == "" || groups[name] || !filter.matches(name) {
					return false
				}
				excluded[name] = true
				return true
			})
		}
		if provider["type"] != "http" {
			continue
		}
		expressions := strings.FieldsFunc(stringField(provider, "exclude-filter"), func(char rune) bool { return char == '`' })
		for _, value := range filter.literals {
			expressions = append(expressions, "(?i)"+strings.ReplaceAll(regexp.QuoteMeta(value), "`", `\x60`))
		}
		for _, expression := range filter.regexps {
			expressions = append(expressions, strings.ReplaceAll(expression.String(), "`", `\x60`))
		}
		if len(expressions) != 0 {
			provider["exclude-filter"] = strings.Join(expressions, "`")
		}
	}
}

func clashHasProviderMembers(group map[string]any, providers map[string]any) bool {
	includeAll := clashTrue(group["include-all"]) || clashTrue(group["include-all-providers"])
	used := singboxStringList(group["use"])
	for name, item := range providers {
		if !includeAll && !slices.Contains(used, name) {
			continue
		}
		provider, _ := item.(map[string]any)
		payload, _ := provider["payload"].([]any)
		if provider["type"] == "http" || len(payload) != 0 {
			return true
		}
	}
	return false
}

func singboxPolicyGroup(kind string) bool {
	switch kind {
	case "selector", "urltest", "fallback":
		return true
	}
	return false
}

func filterSingboxNodes(config map[string]any, patterns []string) map[string]bool {
	if len(patterns) == 0 {
		return nil
	}
	filter := compileExcludeKeywords(patterns)
	excluded := make(map[string]bool)
	for _, key := range []string{"outbounds", "endpoints"} {
		if entries, ok := config[key].([]any); ok {
			config[key] = slices.DeleteFunc(entries, func(value any) bool {
				entry, _ := value.(map[string]any)
				tag, kind := stringField(entry, "tag"), stringField(entry, "type")
				if tag == "" || kind == "direct" || singboxPolicyGroup(kind) || !filter.matches(tag) {
					return false
				}
				excluded[tag] = true
				return true
			})
		}
	}
	outbounds, _ := config["outbounds"].([]any)
	needsDirect := len(outbounds) == 0
	for _, value := range outbounds {
		entry, _ := value.(map[string]any)
		if !singboxPolicyGroup(stringField(entry, "type")) {
			continue
		}
		members := singboxStringList(entry["outbounds"])
		remaining := slices.DeleteFunc(members, func(name string) bool { return excluded[name] })
		if len(remaining) == len(singboxStringList(entry["outbounds"])) {
			continue
		}
		if len(remaining) == 0 {
			remaining, needsDirect = []string{"DIRECT"}, true
		}
		entry["outbounds"] = remaining
		if excluded[stringField(entry, "default")] {
			delete(entry, "default")
		}
	}
	if needsDirect && !namedEntries(config, "tag", "outbounds", "endpoints")["DIRECT"] {
		config["outbounds"] = append(outbounds, map[string]any{"type": "direct", "tag": "DIRECT"})
	}
	for _, key := range []string{"outbounds", "endpoints"} {
		items, _ := config[key].([]any)
		for _, value := range items {
			entry, _ := value.(map[string]any)
			if excluded[stringField(entry, "detour")] {
				delete(entry, "detour")
			}
		}
	}
	return excluded
}

func namedEntries(config map[string]any, field string, keys ...string) map[string]bool {
	names := make(map[string]bool)
	for _, key := range keys {
		rows, _ := config[key].([]any)
		for _, value := range rows {
			entry, _ := value.(map[string]any)
			if name := stringField(entry, field); name != "" {
				names[name] = true
			}
		}
	}
	return names
}
