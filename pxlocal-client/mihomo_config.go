package main

import (
	"bytes"
	"errors"
	"io"
	"path/filepath"
	"strings"

	"go.yaml.in/yaml/v3"
)

func readMihomoYAML(body []byte) (map[string]any, error) {
	config := make(map[string]any)
	d := yaml.NewDecoder(bytes.NewReader(stripBOM(body)))
	if len(body) > maxYAML || d.Decode(&config) != nil || d.Decode(new(any)) != io.EOF {
		return nil, errors.New("需要一份有效的 Clash/Mihomo YAML 配置")
	}
	for _, key := range []string{"proxies", "proxy-groups", "proxy-providers", "rules", "rule-providers"} {
		if _, exists := config[key]; exists {
			return config, nil
		}
	}
	return nil, errors.New("YAML 中未找到 Mihomo 节点、策略组或规则")
}

func mihomoRuntimeYAML(body []byte, c Config, controller, secret string) ([]byte, error) {
	imported, err := readMihomoYAML(body)
	if err != nil {
		return nil, err
	}
	feed := c.clashFeed("mihomo")
	excluded, err := filterMihomoNodes(imported, feed.ExcludeKeywords)
	if err != nil {
		return nil, err
	}
	targets := namedEntries(imported, "name", "proxies", "proxy-groups")
	rows, hasRules := imported["rules"].([]any)
	rows = filterClashFeedRules(rows, c.disabledRulesFor(feed))
	if hasRules {
		imported["rules"] = rows
	}
	proxyTarget := mihomoProxyTarget(imported)
	if len(excluded) != 0 && !targets[proxyTarget] {
		proxyTarget = "DIRECT"
		for _, item := range clashProxies(imported) {
			proxyTarget = item.name
			break
		}
	}
	replaceExcludedClashTargets(rows, excluded, proxyTarget)
	// Keep routing configuration and rebuild all listener and controller settings.
	config := make(map[string]any)
	for _, key := range []string{
		"proxies", "proxy-groups", "proxy-providers", "rules", "rule-providers", "sub-rules",
		"hosts", "ipv6", "unified-delay", "tcp-concurrent", "geodata-mode",
		"geodata-loader", "geosite-matcher", "find-process-mode", "global-client-fingerprint", "sniffer",
	} {
		if value, exists := imported[key]; exists {
			config[key] = value
		}
	}
	// Desktop HTTP/SOCKS5 mode runs without TUN; disable Mihomo's custom DNS
	// hijack so OS/corporate DNS resolves proxy hosts and intranet domains
	// instead of timing out on blocked external UDP 53 or public DoH servers.
	config["dns"] = map[string]any{"enable": false}
	for _, key := range []string{"proxy-providers", "rule-providers"} {
		if providers, ok := config[key].(map[string]any); ok {
			for name, value := range providers {
				provider, ok := value.(map[string]any)
				if !ok {
					continue
				}
				switch provider["type"] {
				case "http":
					provider["path"] = filepath.ToSlash(filepath.Join(key, feedID("", name)))
				case "inline":
					delete(provider, "path")
				default:
					return nil, errors.New("Mihomo 订阅不允许引用本地文件 provider")
				}
			}
		}
	}
	config["port"], config["socks-port"] = c.HTTPPort, c.SOCKSPort
	config["bind-address"], config["allow-lan"] = "127.0.0.1", false
	if c.AllowLAN {
		config["bind-address"], config["allow-lan"] = "*", true
	}
	config["mode"], config["log-level"] = c.Mode, "info"
	config["external-controller"], config["secret"] = controller, secret
	config["tun"] = map[string]any{"enable": false}
	if effectiveTUN(c) {
		config["tun"] = map[string]any{
			"enable": true, "stack": "mixed", "auto-route": true, "auto-detect-interface": true,
			"strict-route": false, "dns-hijack": []string{"any:53", "tcp://any:53"},
		}
		config["dns"] = map[string]any{
			"enable": true, "enhanced-mode": "fake-ip", "fake-ip-range": "198.18.0.1/16",
			"fake-ip-filter":     []string{"*.lan", "*.local", "localhost.ptlogin2.qq.com", "+.msftconnecttest.com", "+.msftncsi.com"},
			"default-nameserver": []string{"223.5.5.5", "119.29.29.29", "1.1.1.1"},
			"nameserver":         []string{"https://dns.alidns.com/dns-query", "https://doh.pub/dns-query", "1.1.1.1"},
		}
	}
	if feed.UseSubscriptionDNS {
		if dns := mihomoFeedDNS(imported); dns != nil {
			config["dns"] = dns
		}
	}
	config["profile"] = map[string]any{"store-selected": true}
	if _, exists := config["find-process-mode"]; !exists {
		for _, rule := range c.CustomRules {
			if rule.Enabled && normalizeRuleType(rule.Type) == "process_name" {
				config["find-process-mode"] = "strict"
				break
			}
		}
	}
	if custom := mihomoCustomRules(c.CustomRules, proxyTarget, targets); len(custom) > 0 {
		existing, _ := config["rules"].([]any)
		merged := make([]any, 0, len(custom)+len(existing))
		for _, line := range custom {
			merged = append(merged, line)
		}
		merged = append(merged, existing...)
		config["rules"] = merged
	}
	return yaml.Marshal(config)
}

func mihomoProxyTarget(imported map[string]any) string {
	groups, _ := imported["proxy-groups"].([]any)
	groupNames := make([]string, 0, len(groups))
	preferred, bestRank := "", len(primaryGroupNames)
	for _, item := range groups {
		m, _ := item.(map[string]any)
		if name := stringField(m, "name"); name != "" {
			groupNames = append(groupNames, name)
			if rank := primaryGroupRank(name); policySelector(stringField(m, "type")) && rank < bestRank {
				preferred, bestRank = name, rank
			}
		}
	}
	if preferred != "" {
		return preferred
	}
	if rows, ok := imported["rules"].([]any); ok {
		for _, row := range rows {
			line, _ := row.(string)
			kind, rest, _ := strings.Cut(strings.TrimSpace(line), ",")
			kind = strings.ToUpper(strings.TrimSpace(kind))
			if kind == "MATCH" || kind == "FINAL" {
				target := strings.TrimSpace(rest)
				if target != "" && !strings.Contains(target, ",") && !clashDirect(target) && !clashReject(target) {
					return target
				}
			}
		}
	}
	for _, name := range groupNames {
		if !clashDirect(name) && !clashReject(name) {
			return name
		}
	}
	if proxies, ok := imported["proxies"].([]any); ok {
		for _, item := range proxies {
			m, _ := item.(map[string]any)
			if name := stringField(m, "name"); name != "" {
				return name
			}
		}
	}
	return "PROXY"
}

func mihomoCustomRules(custom []CustomRule, proxyTarget string, targets ...map[string]bool) []string {
	var lines []string
	for _, rule := range custom {
		if !rule.Enabled {
			continue
		}
		if err := rule.normalize(); err != nil {
			continue
		}
		target := customProxyTarget(rule.Target, proxyTarget, targets)
		switch rule.Action {
		case "direct":
			target = "DIRECT"
		case "reject":
			target = "REJECT"
		}
		kind := clashRuleTypeName(rule.Type, rule.Value)
		if rule.Type == "ip_cidr" {
			lines = append(lines, kind+","+rule.Value+","+target+",no-resolve")
		} else {
			lines = append(lines, kind+","+rule.Value+","+target)
		}
	}
	return lines
}

func (a *app) profilePath(f Feed) string {
	return a.cachePath(f.ID, f.YAML, ".yaml")
}

func safeProfileID(id string) bool {
	if len(id) != 32 {
		return false
	}
	for _, c := range id {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

// Only copy resolver policy. A subscription cannot expose a DNS listener,
// change controller settings or add arbitrary hosts files through this switch.
func mihomoFeedDNS(imported map[string]any) map[string]any {
	src, _ := imported["dns"].(map[string]any)
	if src["enable"] == false || src["nameserver"] == nil {
		return nil
	}
	out := map[string]any{"enable": true}
	for _, key := range []string{
		"ipv6", "enhanced-mode", "fake-ip-range", "fake-ip-filter", "fake-ip-filter-mode",
		"default-nameserver", "proxy-server-nameserver", "proxy-server-nameserver-policy",
		"direct-nameserver", "direct-nameserver-follow-policy", "nameserver", "nameserver-policy",
		"fallback", "fallback-filter", "fallback-lazy-query", "respect-rules", "prefer-h3",
	} {
		if value, ok := src[key]; ok {
			out[key] = value
		}
	}
	return out
}
