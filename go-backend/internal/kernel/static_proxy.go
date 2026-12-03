package kernel

import (
	"fmt"
	"sort"
	"strings"
)

// StaticProxyOutbound describes the upstream SOCKS5/HTTP proxy injected into a
// kernel config.
type StaticProxyOutbound struct {
	ProxyID    int64
	Protocol   string // "socks5" or "http"
	Host       string
	Port       int
	Username   string
	Password   string
	UDPEnabled bool
}

// StaticProxyCredential is one isolated inbound client/user identity routed to
// a static proxy outbound.
type StaticProxyCredential struct {
	UUID      string
	Password  string
	RouteUser string
}

// StaticProxyKernelBinding describes one active binding's server-side injection
// payload for a landing kernel.
type StaticProxyKernelBinding struct {
	BindingID   int64
	InboundID   int64
	Outbound    StaticProxyOutbound
	Credentials []StaticProxyCredential
}

// StaticProxyOutboundTag returns the deterministic kernel outbound tag for a
// pool proxy id.
func StaticProxyOutboundTag(proxyID int64) string {
	return fmt.Sprintf("static-out-%d", proxyID)
}

// ApplyStaticProxyCredential returns a copy of the inbound carrying the client
// credential for a static proxy binding.
func ApplyStaticProxyCredential(in Inbound, cred StaticProxyCredential) Inbound {
	out := in
	out.Users = nil
	switch in.Protocol {
	case ProtocolVLESS, ProtocolVMess:
		out.Settings.UUID = cred.UUID
	case ProtocolTUIC:
		out.Settings.UUID = cred.UUID
		out.Settings.Password = cred.Password
	case ProtocolNaive, ProtocolSOCKS, ProtocolHTTP:
		out.Settings.Username = cred.RouteUser
		out.Settings.Password = cred.Password
	default:
		out.Settings.Password = cred.Password
	}
	return out
}

func injectXrayStaticProxies(cfg obj, inbounds []Inbound, bindings []StaticProxyKernelBinding) error {
	if len(bindings) == 0 {
		return nil
	}
	inboundByID := make(map[int64]Inbound, len(inbounds))
	for _, in := range inbounds {
		inboundByID[in.ID] = in
	}
	rawInbounds, _ := cfg["inbounds"].([]interface{})
	rawByTag := make(map[string]obj, len(rawInbounds))
	for _, item := range rawInbounds {
		if m, ok := item.(obj); ok {
			if tag, _ := m["tag"].(string); tag != "" {
				rawByTag[tag] = m
			}
		}
	}

	sorted := normalizeStaticProxyKernelBindings(bindings)
	var extraOutbounds []interface{}
	var staticRules []interface{}
	outboundSeen := make(map[string]bool)

	for _, b := range sorted {
		in, ok := inboundByID[b.InboundID]
		if !ok {
			continue
		}
		rawIn := rawByTag[in.Tag()]
		if rawIn == nil || len(b.Credentials) == 0 {
			continue
		}
		settings, _ := rawIn["settings"].(obj)
		if settings == nil {
			continue
		}

		routeUsers := make([]string, 0, len(b.Credentials))
		for _, cred := range b.Credentials {
			if cred.RouteUser == "" {
				continue
			}
			if err := appendXrayStaticProxyClient(in, settings, cred); err != nil {
				return fmt.Errorf("入站 %d 静态 IP 注入失败: %w", in.ID, err)
			}
			routeUsers = append(routeUsers, cred.RouteUser)
		}
		if len(routeUsers) == 0 {
			continue
		}

		tag := staticProxyOutboundTagForInbound(b.Outbound.ProxyID, in)
		if !outboundSeen[tag] {
			outboundSeen[tag] = true
			ob, err := buildXrayStaticProxyOutbound(b.Outbound)
			if err != nil {
				return err
			}
			ob["tag"] = tag
			extraOutbounds = append(extraOutbounds, ob)
		}

		tags := []string{in.Tag()}
		if !b.Outbound.UDPEnabled || strings.EqualFold(b.Outbound.Protocol, "http") {
			staticRules = append(staticRules, obj{
				"type":        "field",
				"inboundTag":  tags,
				"user":        routeUsers,
				"network":     "udp",
				"outboundTag": "block",
			})
		}
		staticRules = append(staticRules, obj{
			"type":        "field",
			"inboundTag":  tags,
			"user":        routeUsers,
			"outboundTag": tag,
		})
	}

	if len(staticRules) == 0 {
		return nil
	}

	outbounds, _ := cfg["outbounds"].([]interface{})
	cfg["outbounds"] = append(outbounds, extraOutbounds...)

	routing, _ := cfg["routing"].(obj)
	if routing == nil {
		routing = obj{}
	}
	if _, ok := routing["domainStrategy"]; !ok {
		routing["domainStrategy"] = "AsIs"
	}
	existingRules, _ := routing["rules"].([]interface{})
	routing["rules"] = mergeStaticProxyRules(existingRules, staticRules, "inboundTag", "user", "outboundTag", "block")
	cfg["routing"] = routing
	return nil
}

func injectSingboxStaticProxies(cfg obj, inbounds []Inbound, bindings []StaticProxyKernelBinding) error {
	if len(bindings) == 0 {
		return nil
	}
	inboundByID := make(map[int64]Inbound, len(inbounds))
	for _, in := range inbounds {
		inboundByID[in.ID] = in
	}
	rawInbounds, _ := cfg["inbounds"].([]interface{})
	rawByTag := make(map[string]obj, len(rawInbounds))
	for _, item := range rawInbounds {
		if m, ok := item.(obj); ok {
			if tag, _ := m["tag"].(string); tag != "" {
				rawByTag[tag] = m
			}
		}
	}

	sorted := normalizeStaticProxyKernelBindings(bindings)
	var extraOutbounds []interface{}
	var staticRules []interface{}
	outboundSeen := make(map[string]bool)

	for _, b := range sorted {
		in, ok := inboundByID[b.InboundID]
		if !ok {
			continue
		}
		rawIn := rawByTag[in.Tag()]
		if rawIn == nil || len(b.Credentials) == 0 {
			continue
		}

		authUsers := make([]string, 0, len(b.Credentials))
		for _, cred := range b.Credentials {
			if cred.RouteUser == "" {
				continue
			}
			if err := appendSingboxStaticProxyUser(in, rawIn, cred); err != nil {
				return fmt.Errorf("入站 %d 静态 IP 注入失败: %w", in.ID, err)
			}
			authUsers = append(authUsers, cred.RouteUser)
		}
		if len(authUsers) == 0 {
			continue
		}

		tag := staticProxyOutboundTagForInbound(b.Outbound.ProxyID, in)
		if !outboundSeen[tag] {
			outboundSeen[tag] = true
			ob, err := buildSingboxStaticProxyOutbound(b.Outbound)
			if err != nil {
				return err
			}
			ob["tag"] = tag
			extraOutbounds = append(extraOutbounds, ob)
		}

		tags := []string{in.Tag()}
		if !b.Outbound.UDPEnabled || strings.EqualFold(b.Outbound.Protocol, "http") {
			staticRules = append(staticRules, obj{
				"inbound":   tags,
				"auth_user": authUsers,
				"network":   "udp",
				"action":    "reject",
			})
		}
		staticRules = append(staticRules, obj{
			"inbound":   tags,
			"auth_user": authUsers,
			"outbound":  tag,
		})
	}

	if len(staticRules) == 0 {
		return nil
	}

	outbounds, _ := cfg["outbounds"].([]interface{})
	cfg["outbounds"] = append(outbounds, extraOutbounds...)

	route, _ := cfg["route"].(obj)
	if route == nil {
		route = obj{}
	}
	if _, ok := route["final"]; !ok {
		route["final"] = "direct"
	}
	existingRules, _ := route["rules"].([]interface{})
	route["rules"] = mergeStaticProxyRules(existingRules, staticRules, "inbound", "auth_user", "action", "reject")
	cfg["route"] = route
	return nil
}

func normalizeStaticProxyKernelBindings(bindings []StaticProxyKernelBinding) []StaticProxyKernelBinding {
	out := make([]StaticProxyKernelBinding, len(bindings))
	for i, b := range bindings {
		creds := make([]StaticProxyCredential, len(b.Credentials))
		copy(creds, b.Credentials)
		sort.Slice(creds, func(x, y int) bool {
			return creds[x].RouteUser < creds[y].RouteUser
		})
		b.Credentials = creds
		out[i] = b
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].InboundID != out[j].InboundID {
			return out[i].InboundID < out[j].InboundID
		}
		return out[i].BindingID < out[j].BindingID
	})
	return out
}

func appendXrayStaticProxyClient(in Inbound, settings obj, cred StaticProxyCredential) error {
	switch in.Protocol {
	case ProtocolVLESS:
		c := obj{"id": cred.UUID, "email": cred.RouteUser}
		if in.Settings.Flow != "" {
			c["flow"] = in.Settings.Flow
		}
		clients, _ := settings["clients"].([]interface{})
		settings["clients"] = append(clients, c)
	case ProtocolVMess:
		c := obj{"id": cred.UUID, "email": cred.RouteUser}
		clients, _ := settings["clients"].([]interface{})
		settings["clients"] = append(clients, c)
	case ProtocolTrojan:
		c := obj{"password": cred.Password, "email": cred.RouteUser}
		clients, _ := settings["clients"].([]interface{})
		settings["clients"] = append(clients, c)
	case ProtocolHTTP:
		acc := obj{"user": cred.RouteUser, "pass": cred.Password}
		accounts, _ := settings["accounts"].([]interface{})
		settings["accounts"] = append(accounts, acc)
	default:
		return fmt.Errorf("Xray 协议 %s 不支持静态 IP 路由", in.Protocol)
	}
	return nil
}

func appendSingboxStaticProxyUser(in Inbound, rawIn obj, cred StaticProxyCredential) error {
	var item obj
	switch in.Protocol {
	case ProtocolVLESS:
		item = obj{"uuid": cred.UUID, "name": cred.RouteUser}
		if in.Settings.Flow != "" {
			item["flow"] = in.Settings.Flow
		}
	case ProtocolVMess:
		item = obj{"uuid": cred.UUID, "alterId": 0, "name": cred.RouteUser}
	case ProtocolTrojan, ProtocolHysteria2, ProtocolAnyTLS:
		item = obj{"password": cred.Password, "name": cred.RouteUser}
	case ProtocolTUIC:
		item = obj{"uuid": cred.UUID, "password": cred.Password, "name": cred.RouteUser}
	case ProtocolNaive, ProtocolSOCKS, ProtocolHTTP:
		item = obj{"username": cred.RouteUser, "password": cred.Password}
	default:
		return fmt.Errorf("sing-box 协议 %s 不支持静态 IP 路由", in.Protocol)
	}
	users, _ := rawIn["users"].([]interface{})
	rawIn["users"] = append(users, item)
	return nil
}

func buildXrayStaticProxyOutbound(out StaticProxyOutbound) (obj, error) {
	proto := strings.ToLower(strings.TrimSpace(out.Protocol))
	switch proto {
	case "socks5", "socks":
		proto = "socks"
	case "http":
		proto = "http"
	default:
		return nil, fmt.Errorf("不支持的静态代理协议: %s", out.Protocol)
	}
	server := obj{
		"address": strings.Trim(strings.TrimSpace(out.Host), "[]"),
		"port":    out.Port,
	}
	if out.Username != "" || out.Password != "" {
		server["users"] = []interface{}{obj{"user": out.Username, "pass": out.Password}}
	}
	return obj{
		"tag":      StaticProxyOutboundTag(out.ProxyID),
		"protocol": proto,
		"settings": obj{"servers": []interface{}{server}},
	}, nil
}

func buildSingboxStaticProxyOutbound(out StaticProxyOutbound) (obj, error) {
	proto := strings.ToLower(strings.TrimSpace(out.Protocol))
	host := strings.Trim(strings.TrimSpace(out.Host), "[]")
	ob := obj{
		"tag":         StaticProxyOutboundTag(out.ProxyID),
		"server":      host,
		"server_port": out.Port,
	}
	switch proto {
	case "socks5", "socks":
		ob["type"] = "socks"
		ob["version"] = "5"
	case "http":
		ob["type"] = "http"
	default:
		return nil, fmt.Errorf("不支持的静态代理协议: %s", out.Protocol)
	}
	if out.Username != "" || out.Password != "" {
		ob["username"] = out.Username
		ob["password"] = out.Password
	}
	return ob, nil
}

// Share an outbound across unrestricted inbounds. The egress pass patches
// each restricted inbound's own copy and rejects an incompatible next hop.
func staticProxyOutboundTagForInbound(proxyID int64, in Inbound) string {
	tag := StaticProxyOutboundTag(proxyID)
	if in.OutboundIPStrategy == "" || in.OutboundIPStrategy == OutboundIPAuto {
		return tag
	}
	return fmt.Sprintf("%s-%s", tag, in.Tag())
}

func isStaticProxyOutboundForInbound(tag string, in Inbound) bool {
	return strings.HasPrefix(tag, "static-out-") && strings.HasSuffix(tag, "-"+in.Tag())
}

func mergeStaticProxyRules(existing, static []interface{}, inboundKey, userKey, actionKey, deny string) []interface{} {
	var sniff, remaining, blocked []interface{}
	for _, value := range existing {
		rule := value.(obj)
		if rule["action"] == "sniff" {
			sniff = append(sniff, rule)
			continue
		}
		remaining = append(remaining, rule)
		if rule[actionKey] != deny || rule[userKey] != nil {
			continue
		}
		for _, staticValue := range static {
			staticRule := staticValue.(obj)
			if staticRule["network"] == "udp" {
				continue
			}
			tags := staticRule[inboundKey].([]string)
			if rule[inboundKey] != nil && !containsInboundTag(rule[inboundKey], tags) {
				continue
			}
			scoped := make(obj, len(rule)+2)
			for key, value := range rule {
				scoped[key] = value
			}
			scoped[inboundKey], scoped[userKey] = tags, staticRule[userKey]
			blocked = append(blocked, scoped)
		}
	}
	merged := append(sniff, blocked...)
	merged = append(merged, static...)
	return append(merged, remaining...)
}
