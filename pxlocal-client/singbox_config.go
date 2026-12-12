package main

import (
	"encoding/json"
	"errors"
	"net/url"
	"slices"
	"strings"
)

func readSingboxJSON(body []byte) (map[string]any, error) {
	var imported map[string]any
	if len(body) > maxYAML || json.Unmarshal(stripBOM(body), &imported) != nil {
		return nil, errors.New("需要一份有效的 sing-box JSON 配置")
	}
	outbounds, ok := imported["outbounds"].([]any)
	if !ok || len(outbounds) == 0 {
		return nil, errors.New("sing-box 配置中没有出站节点")
	}
	config := make(map[string]any)
	for _, key := range []string{"outbounds", "endpoints", "route", "dns", "ntp"} {
		if value, ok := imported[key]; ok {
			config[key] = value
		}
	}
	route, _ := config["route"].(map[string]any)
	if sets, ok := route["rule_set"].([]any); ok {
		for _, value := range sets {
			set, _ := value.(map[string]any)
			switch set["type"] {
			case "remote":
				u, err := url.Parse(stringField(set, "url"))
				if err != nil || u.Hostname() == "" || (u.Scheme != "http" && u.Scheme != "https") || u.User != nil {
					return nil, errors.New("sing-box 远程规则集需要有效的 HTTP(S) 地址")
				}
			case "inline":
			default:
				return nil, errors.New("sing-box 不允许本地文件 rule_set")
			}
		}
	}
	if singboxFileReference(config) {
		return nil, errors.New("sing-box 配置不允许引用本地文件")
	}
	return config, nil
}

func singboxFileReference(value any) bool {
	switch item := value.(type) {
	case map[string]any:
		for key, child := range item {
			// Transport paths are URL paths. Other *_path options could open a
			// file such as a private key, certificate, or DNS hosts file.
			if strings.HasSuffix(key, "_path") || key == "certificate_provider" ||
				key == "path" && (item["type"] == "hosts" || item["type"] == "local") {
				return true
			}
			if singboxFileReference(child) {
				return true
			}
		}
	case []any:
		for _, child := range item {
			if singboxFileReference(child) {
				return true
			}
		}
	}
	return false
}

func stringField(m map[string]any, field string) string {
	value, _ := m[field].(string)
	return value
}

func singboxRuntimeJSON(body []byte, c Config, controller, secret string) ([]byte, error) {
	config, err := readSingboxJSON(body)
	if err != nil {
		return nil, err
	}
	feed := c.clashFeed("singbox")
	excluded, err := filterSingboxNodes(config, feed.ExcludeKeywords)
	if err != nil {
		return nil, err
	}
	config["log"] = map[string]any{"level": "warn"}
	host := proxyListenHost(c.AllowLAN)
	inbounds := []map[string]any{
		{"type": "http", "tag": "http-in", "listen": host, "listen_port": c.HTTPPort},
		{"type": "socks", "tag": "socks-in", "listen": host, "listen_port": c.SOCKSPort},
	}
	tun := effectiveTUN(c)
	if tun {
		inbounds = append(inbounds, map[string]any{
			"type": "tun", "tag": "tun-in", "address": []string{"172.19.0.1/30"},
			"auto_route": true, "strict_route": false, "stack": "mixed",
		})
	}
	config["inbounds"] = inbounds
	config["experimental"] = map[string]any{
		"clash_api":  map[string]any{"external_controller": controller, "secret": secret, "default_mode": c.Mode},
		"cache_file": map[string]any{"enabled": true, "path": "flyxmesh-cache.db"},
	}
	outbounds := config["outbounds"].([]any)
	tags := make(map[string]bool)
	for _, key := range []string{"outbounds", "endpoints"} {
		items, _ := config[key].([]any)
		for _, item := range items {
			out, _ := item.(map[string]any)
			tags[stringField(out, "tag")] = true
		}
	}
	global, groupRank := "", len(primaryGroupNames)
	for _, item := range outbounds {
		out, _ := item.(map[string]any)
		if kind := stringField(out, "type"); kind == "selector" || kind == "urltest" {
			delete(out, "interrupt_exist_connections")
			if c.InterruptOnSwitch {
				out["interrupt_exist_connections"] = true
			}
		}
		if !policySelector(stringField(out, "type")) {
			continue
		}
		name := stringField(out, "tag")
		if rank := primaryGroupRank(name); rank < groupRank {
			global, groupRank = name, rank
		}
		if remembered := c.XrayGroups[name]; slices.Contains(singboxStringList(out["outbounds"]), remembered) {
			out["default"] = remembered
		}
	}
	direct := "flyxmesh-direct"
	for tags[direct] {
		direct += "-"
	}
	route, _ := config["route"].(map[string]any)
	if route == nil {
		route = make(map[string]any)
		config["route"] = route
	}
	if _, exists := route["find_process"]; !exists {
		route["find_process"] = true
	}
	final := stringField(route, "final")
	if excluded[final] {
		final = ""
		delete(route, "final")
	}
	if final == "" {
		first, _ := outbounds[0].(map[string]any)
		final = stringField(first, "tag")
		if final == "" {
			return nil, errors.New("sing-box 首个出站节点缺少 tag")
		}
	}
	if global == "" {
		global = final
	}
	config["outbounds"] = append(outbounds, map[string]any{"type": "direct", "tag": direct})
	// Remove interface discovery used by TUN exports. Desktop inbounds use the
	// OS routing table and OS/corporate system DNS directly so proxy hosts and
	// intranet domains resolve even when external UDP 53 / public DoH are blocked.
	delete(route, "auto_detect_interface")
	if tun {
		route["auto_detect_interface"] = true
	}
	dns, _ := config["dns"].(map[string]any)
	servers, _ := dns["servers"].([]any)
	if !feed.UseSubscriptionDNS || len(servers) == 0 {
		config["dns"] = map[string]any{
			"servers": []map[string]any{{"type": "local", "tag": "dns-local"}},
			"final":   "dns-local",
		}
		route["default_domain_resolver"] = "dns-local"
	} else if route["default_domain_resolver"] == nil {
		// Preserve system resolution for the proxy host. A default pointing
		// back at a proxied DoH server would create a bootstrap loop.
		bootstrap := "flyxmesh-bootstrap"
		used := namedEntries(dns, "tag", "servers")
		for used[bootstrap] {
			bootstrap += "-"
		}
		dns["servers"] = append(servers, map[string]any{"type": "local", "tag": bootstrap})
		route["default_domain_resolver"] = bootstrap
	}
	original, _ := route["rules"].([]any)
	disabled := c.disabledRulesFor(feed)
	original = filterSingboxRules(original, disabled, excluded, global)
	if disabled[feedRuleKey("FINAL", "")] {
		route["final"] = direct
	}
	prepended := []any{
		map[string]any{"ip_is_private": true, "outbound": direct},
		map[string]any{"domain_suffix": []string{"localhost", ".localhost", "local", ".local"}, "outbound": direct},
		map[string]any{"clash_mode": "direct", "outbound": direct},
		map[string]any{"clash_mode": "global", "outbound": global},
		map[string]any{"clash_mode": "rule", "action": "sniff"},
	}
	prepended = append(prepended, singboxCustomRules(c.CustomRules, global, direct, tags)...)
	if tun {
		prepended = append([]any{map[string]any{"protocol": "dns", "action": "hijack-dns"}}, prepended...)
	}
	route["rules"] = append(prepended, original...)
	return json.MarshalIndent(config, "", "  ")
}

func singboxCustomRules(custom []CustomRule, proxyTag, directTag string, targets ...map[string]bool) []any {
	var out []any
	for _, rule := range custom {
		if !rule.Enabled {
			continue
		}
		if err := rule.normalize(); err != nil {
			continue
		}
		entry := map[string]any{"clash_mode": "rule"}
		switch rule.Type {
		case "domain_suffix":
			entry["domain_suffix"] = []string{rule.Value}
		case "domain":
			entry["domain"] = []string{rule.Value}
		case "domain_keyword":
			entry["domain_keyword"] = []string{rule.Value}
		case "ip_cidr":
			entry["ip_cidr"] = []string{rule.Value}
		case "process_name":
			entry["process_name"] = []string{rule.Value}
		default:
			continue
		}
		switch rule.Action {
		case "direct":
			entry["outbound"] = directTag
		case "reject":
			entry["action"] = "reject"
		default:
			entry["outbound"] = customProxyTarget(rule.Target, proxyTag, targets)
		}
		out = append(out, entry)
	}
	return out
}
