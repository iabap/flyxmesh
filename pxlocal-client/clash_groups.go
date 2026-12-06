package main

import (
	"errors"
	"regexp"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"
)

var primaryGroupNames = []string{"节点选择", "代理", "proxy", "select", "代理选择"}

func primaryGroupRank(name string) int {
	label := strings.TrimFunc(strings.ToLower(name), func(r rune) bool {
		return !unicode.IsLetter(r) && !unicode.IsNumber(r)
	})
	if index := slices.Index(primaryGroupNames, label); index >= 0 {
		return index
	}
	return len(primaryGroupNames)
}

func validPolicyName(name string) bool {
	return strings.TrimSpace(name) == name && name != "" && len(name) <= 4096 &&
		utf8.ValidString(name) && !strings.ContainsFunc(name, unicode.IsControl)
}

func validateGroupSelections(groups map[string]string) error {
	for group, name := range groups {
		if !validPolicyName(group) || !validPolicyName(name) {
			return errors.New("策略组或成员名称无效")
		}
	}
	return nil
}

func policySelector(kind string) bool {
	return strings.EqualFold(kind, "select") || strings.EqualFold(kind, "selector")
}

func clashGroupType(kind string) string {
	switch strings.ToLower(kind) {
	case "select", "selector":
		return "Selector"
	case "url-test", "urltest":
		return "URLTest"
	case "fallback":
		return "Fallback"
	case "load-balance", "loadbalance":
		return "LoadBalance"
	default:
		return kind
	}
}

type clashProxyDescriptor struct {
	name, rawType, protocol string
}

func clashProxies(config map[string]any) []clashProxyDescriptor {
	rows, _ := config["proxies"].([]any)
	proxies := make([]clashProxyDescriptor, 0, len(rows))
	for _, row := range rows {
		proxy, _ := row.(map[string]any)
		name := stringField(proxy, "name")
		if name == "" {
			continue
		}
		rawType := strings.ToLower(stringField(proxy, "type"))
		protocol := rawType
		switch rawType {
		case "socks":
			protocol = "socks5"
		case "shadowsocks":
			protocol = "ss"
		case "hy2":
			protocol = "hysteria2"
		case "http":
			if clashTrue(proxy["tls"]) {
				protocol = "https"
			}
		}
		proxies = append(proxies, clashProxyDescriptor{name, rawType, protocol})
	}
	return proxies
}

func clashTrue(value any) bool {
	switch v := value.(type) {
	case bool:
		return v
	case string:
		switch strings.ToLower(strings.TrimSpace(v)) {
		case "true", "yes", "1":
			return true
		}
	case int:
		return v == 1
	}
	return false
}

func clashPatterns(raw string) []*regexp.Regexp {
	var patterns []*regexp.Regexp
	for _, part := range strings.Split(raw, "`") {
		if part = strings.TrimSpace(part); part != "" {
			// Skip expressions unsupported by RE2, and keep any valid alternatives.
			if pattern, err := regexp.Compile("(?i)" + part); err == nil {
				patterns = append(patterns, pattern)
			}
		}
	}
	return patterns
}

func matchesClashPattern(name string, patterns []*regexp.Regexp) bool {
	return slices.ContainsFunc(patterns, func(pattern *regexp.Regexp) bool {
		return pattern.MatchString(name)
	})
}

func clashGroupMembers(group map[string]any, proxies []clashProxyDescriptor) []string {
	var members []string
	seen := make(map[string]bool)
	add := func(name string) {
		if !seen[name] {
			seen[name] = true
			members = append(members, name)
		}
	}
	for _, name := range singboxStringList(group["proxies"]) {
		add(name)
	}
	if !clashTrue(group["include-all"]) && !clashTrue(group["include-all-proxies"]) {
		return members
	}
	include := clashPatterns(stringField(group, "filter"))
	exclude := clashPatterns(stringField(group, "exclude-filter"))
	types := make(map[string]bool)
	for _, kind := range strings.Split(strings.ToLower(stringField(group, "exclude-type")), "|") {
		if kind = strings.TrimSpace(kind); kind != "" {
			types[kind] = true
		}
	}
	for _, proxy := range proxies {
		if types[proxy.rawType] || types[proxy.protocol] ||
			len(include) > 0 && !matchesClashPattern(proxy.name, include) || matchesClashPattern(proxy.name, exclude) {
			continue
		}
		add(proxy.name)
	}
	return members
}

func groupCurrent(entry map[string]any, members []string, remembered string) string {
	if policySelector(stringField(entry, "type")) && slices.Contains(members, remembered) {
		return remembered
	}
	for _, key := range []string{"current", "default"} {
		if name := stringField(entry, key); slices.Contains(members, name) {
			return name
		}
	}
	if len(members) > 0 {
		return members[0]
	}
	return ""
}
