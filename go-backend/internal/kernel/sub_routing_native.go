package kernel

import (
	"fmt"
	"net/netip"
	"strconv"
	"strings"
)

const tailscaleEndpoint = "flyx-tailscale"

func (p *SubscriptionRouting) parallelEnabled() bool {
	return p.ParallelDNS && p.Mode == "smart" && !p.InlineOnly
}

func (p *SubscriptionRouting) proxyIPv4() bool {
	// Keep the original checkbox working on existing subscriptions.
	return p.IPv6 == "compat" || p.IPv6 == "" && p.ProxyIPv4Only
}

func (p *SubscriptionRouting) validateNative() ([]routingMatch, error) {
	switch p.SingboxVersion {
	case "", "auto", "1.12", "1.14":
	default:
		return nil, fmt.Errorf("未知的 sing-box 目标版本")
	}
	switch p.Platform {
	case "", "auto", "linux", "windows", "macos", "android", "ios":
	default:
		return nil, fmt.Errorf("未知运行平台")
	}
	switch p.TUN {
	case "", "inherit", "on", "off":
	default:
		return nil, fmt.Errorf("未知 TUN 模式")
	}
	switch p.IPv6 {
	case "", "compat", "ipv4", "dual":
	default:
		return nil, fmt.Errorf("未知 IPv6 模式")
	}
	for _, v := range []string{p.LocalTransport, p.RemoteTransport} {
		if v != "" && v != "doh" && v != "dot" {
			return nil, fmt.Errorf("DNS 传输方式应为 DoH 或 DoT")
		}
	}
	if port := p.ClashAPIPort; port != 0 && (port < 1024 || port > 65535 || port == 2080 || port == 7890) {
		return nil, fmt.Errorf("Clash API 端口应为 1024 到 65535，避开 2080 和 7890")
	}
	if p.IntranetDNS == "" {
		if strings.TrimSpace(p.IntranetDomains) != "" {
			return nil, fmt.Errorf("请指定内网 DNS 地址")
		}
		return nil, nil
	}
	ip, err := netip.ParseAddr(p.IntranetDNS)
	if err != nil || ip.Zone() != "" || ip.Is4In6() || !ip.IsPrivate() && !netip.MustParsePrefix("100.64.0.0/10").Contains(ip) {
		return nil, fmt.Errorf("内网 DNS 仅支持私有 IPv4、IPv6 或共享地址段的 IP")
	}
	if len(p.IntranetDomains) > 4096 {
		return nil, fmt.Errorf("内网域名最多 4096 字节")
	}
	var out []routingMatch
	seen := map[string]bool{}
	for _, domain := range strings.Fields(p.IntranetDomains) {
		m, err := parseRoutingMatch(domain)
		if err != nil || m.kind != "domain_suffix" {
			return nil, fmt.Errorf("内网域名请填写以空格或换行分隔的域名后缀")
		}
		if !seen[m.value] {
			out = append(out, m)
			seen[m.value] = true
		}
		if len(out) > 32 {
			return nil, fmt.Errorf("内网域名最多 32 条")
		}
	}
	return out, nil
}

func (o SubOptions) nativeClashSettings() yamlNode {
	p := o.Routing
	var out yamlNode
	if p.IPv6 != "" {
		out = append(out, yamlField{"ipv6", p.IPv6 != "ipv4"})
	}
	if p.TUN == "off" {
		out = append(out, yamlField{"tun", yamlNode{{"enable", false}}})
	}
	if p.TUN == "on" {
		tun := yamlNode{{"enable", true}, {"stack", "mixed"}, {"auto-route", true}, {"auto-detect-interface", true}, {"dns-hijack", []string{"any:53", "tcp://any:53"}}}
		switch p.Platform {
		case "linux":
			tun = append(tun, yamlField{"mtu", 1500})
		case "windows":
			tun = append(tun, yamlField{"strict-route", true})
		case "android", "ios":
			tun = append(tun, yamlField{"mtu", 1400})
		case "macos":
			tun = append(tun, yamlField{"mtu", 1500})
		}
		out = append(out, yamlField{"tun", tun})
	}
	if p.ClashAPIPort != 0 && o.ControllerSecret != "" {
		out = append(out, yamlField{"external-controller", "127.0.0.1:" + strconv.Itoa(p.ClashAPIPort)}, yamlField{"secret", o.ControllerSecret})
	}
	return out
}

func (o SubOptions) applySingboxSettings(cfg obj, endpoints *[]interface{}) {
	p := o.Routing
	inbounds := cfg["inbounds"].([]interface{})
	if p.TUN == "off" {
		cfg["inbounds"] = inbounds[1:]
	} else {
		tun := inbounds[0].(obj)
		if p.IPv6 == "ipv4" {
			tun["address"] = []string{"172.19.0.1/30"}
		}
		if p.TUN == "on" {
			switch p.Platform {
			case "linux":
				tun["stack"] = "system"
			case "windows":
				tun["strict_route"] = true
			case "macos":
				tun["mtu"] = 1500
			case "ios", "android":
				tun["mtu"] = 1400
			}
		}
	}
	if p.ClashAPIPort != 0 && o.ControllerSecret != "" {
		cfg["experimental"].(obj)["clash_api"] = obj{"external_controller": "127.0.0.1:" + strconv.Itoa(p.ClashAPIPort), "secret": o.ControllerSecret}
	}
	// Never distribute an auth_key. Login and state belong to the device.
	if p.Tailscale && o.SingboxSnell {
		*endpoints = append(*endpoints, obj{"type": "tailscale", "tag": tailscaleEndpoint, "accept_routes": false})
		route := cfg["route"].(obj)
		rules := route["rules"].([]interface{})
		// Preferred peers must be evaluated before the LAN/CGNAT shortcut.
		route["rules"] = append([]interface{}{rules[0], rules[1], obj{"preferred_by": tailscaleEndpoint, "outbound": tailscaleEndpoint}}, rules[2:]...)
	}
}
