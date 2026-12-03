package static_proxy

import (
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"go-backend/internal/kernel"
	"go-backend/internal/store/model"
)

// ValidateInboundCompatibility reports whether an inbound can host
// server-side static proxy bindings.
func ValidateInboundCompatibility(kernelType string, row model.NodeInbound) error {
	if row.SourceID > 0 {
		return errors.New("外部导入节点不支持绑定静态 IP（仅面板托管的落地节点支持）")
	}
	if strings.TrimSpace(row.Extra) != "" {
		return errors.New("携带自定义高级配置 JSON 的入站暂不支持绑定静态 IP")
	}
	switch kernelType {
	case kernel.TypeXray:
		switch row.Protocol {
		case kernel.ProtocolVLESS, kernel.ProtocolVMess, kernel.ProtocolTrojan, kernel.ProtocolHTTP:
			return nil
		case kernel.ProtocolSOCKS:
			return errors.New("Xray SOCKS 入站的 UDP 流量无法按账号安全路由，请使用其他入站")
		case kernel.ProtocolShadowsocks:
			return errors.New("Xray Shadowsocks 入站暂不支持静态 IP 绑定，请使用 VLESS / VMess / Trojan 入站")
		default:
			return fmt.Errorf("Xray 协议 %s 不支持静态 IP 多用户路由", row.Protocol)
		}
	case kernel.TypeSingbox:
		switch row.Protocol {
		case kernel.ProtocolVLESS, kernel.ProtocolVMess, kernel.ProtocolTrojan,
			kernel.ProtocolHysteria2, kernel.ProtocolTUIC, kernel.ProtocolAnyTLS,
			kernel.ProtocolNaive, kernel.ProtocolSOCKS, kernel.ProtocolHTTP:
			return nil
		case kernel.ProtocolShadowsocks, kernel.ProtocolSnell, kernel.ProtocolWireGuard:
			return fmt.Errorf("sing-box 协议 %s 为单凭据入站，不支持按账号路由到静态 IP", row.Protocol)
		default:
			return fmt.Errorf("sing-box 协议 %s 不支持静态 IP 多用户路由", row.Protocol)
		}
	default:
		return fmt.Errorf("内核 %s 不支持服务端静态 IP 链式出站（仅支持 Xray / sing-box）", kernelType)
	}
}

// IsProxyActive reports whether a pool proxy is enabled and unexpired at nowMs.
func IsProxyActive(p *model.StaticProxy, nowMs int64) bool {
	if p == nil || !p.Enabled {
		return false
	}
	if p.ExpiresAt != nil && *p.ExpiresAt > 0 && *p.ExpiresAt <= nowMs {
		return false
	}
	return true
}

// IsProxyExpired reports whether a pool proxy has passed its expiration timestamp.
func IsProxyExpired(p *model.StaticProxy, nowMs int64) bool {
	return p != nil && p.ExpiresAt != nil && *p.ExpiresAt > 0 && *p.ExpiresAt <= nowMs
}

// ParseTags decodes a JSON-encoded tag slice safely.
func ParseTags(raw string) []string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return []string{}
	}
	var out []string
	if err := json.Unmarshal([]byte(raw), &out); err != nil {
		return []string{}
	}
	return NormalizeTags(out)
}

// NormalizeTags trims, deduplicates, and bounds tags.
func NormalizeTags(tags []string) []string {
	out := make([]string, 0, len(tags))
	seen := make(map[string]bool, len(tags))
	for _, raw := range tags {
		tag := strings.TrimSpace(raw)
		if tag == "" || seen[tag] {
			continue
		}
		runes := []rune(tag)
		if len(runes) > 32 {
			tag = string(runes[:32])
		}
		seen[tag] = true
		out = append(out, tag)
		if len(out) >= 20 {
			break
		}
	}
	return out
}

// MarshalTags encodes tags as a JSON array string.
func MarshalTags(tags []string) string {
	b, err := json.Marshal(NormalizeTags(tags))
	if err != nil {
		return "[]"
	}
	return string(b)
}

// NormalizeCountryCode normalizes a 2-letter ISO region code to uppercase.
func NormalizeCountryCode(raw string) string {
	code := strings.ToUpper(strings.TrimSpace(raw))
	if len(code) > 8 {
		code = code[:8]
	}
	return code
}

// ValidateStaticProxyInput validates and normalizes fields for create/update.
func ValidateStaticProxyInput(name, protocol, host string, port int, udpEnabled bool) (string, string, string, bool, error) {
	name = strings.TrimSpace(name)
	if name == "" || len([]rune(name)) > 100 {
		return "", "", "", false, errors.New("名称不能为空且不超过 100 个字")
	}
	proto, ok := NormalizeProtocol(protocol)
	if !ok {
		return "", "", "", false, errors.New("协议仅支持 socks5 或 http")
	}
	host = strings.Trim(strings.TrimSpace(host), "[]")
	if !isValidProxyHost(host) {
		return "", "", "", false, errors.New("代理地址格式无效")
	}
	if port < 1 || port > 65535 {
		return "", "", "", false, errors.New("端口必须在 1-65535 之间")
	}
	// HTTP CONNECT only carries TCP; keep UDP disabled for HTTP proxies.
	if proto == model.StaticProxyProtocolHTTP {
		udpEnabled = false
	}
	return name, proto, host, udpEnabled, nil
}

// SubscriptionRouteUser builds the kernel route user tag for a binding when
// used by a specific share subscription.
func SubscriptionRouteUser(bindingID, subID int64) string {
	return fmt.Sprintf("static-bind-%d-s%d", bindingID, subID)
}

// BindingRouteUser builds the canonical route user tag for a binding.
func BindingRouteUser(bindingID int64) string {
	return fmt.Sprintf("static-bind-%d", bindingID)
}

// SubscriptionEligibleForStaticProxy checks the Phase-1 metering trade-off:
// bindings are only distributed to active share subscriptions without traffic
// limits or online IP limits so shared per-proxy outbounds remain deduplicated.
func SubscriptionEligibleForStaticProxy(s *model.Subscription, now time.Time) (bool, string) {
	if s == nil {
		return false, "订阅不存在"
	}
	if s.Kind != model.SubscriptionShare {
		return false, "仅支持分享订阅"
	}
	if s.Enabled != 1 {
		return false, "订阅已停用"
	}
	if s.ExpireTime > 0 && s.ExpireTime <= now.UnixMilli() {
		return false, "订阅已过期"
	}
	if s.TrafficLimit > 0 {
		return false, "已启用流量上限的订阅暂不支持分发静态 IP 组合"
	}
	if s.MaxOnlineIPs > 0 {
		return false, "已启用在线 IP 限制的订阅暂不支持分发静态 IP 组合"
	}
	return true, ""
}

// ValidateKernelVersion checks support for per-user static routing.
func ValidateKernelVersion(kernelType, version string) error {
	if kernelType != kernel.TypeSingbox || version == "latest" {
		return nil
	}
	version = strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(version), "sing-box version "))
	parts := strings.Split(strings.TrimPrefix(version, "v"), ".")
	if len(parts) >= 2 {
		major, majorErr := strconv.Atoi(parts[0])
		minor, minorErr := strconv.Atoi(strings.SplitN(parts[1], "-", 2)[0])
		if majorErr == nil && minorErr == nil && (major > 1 || major == 1 && minor >= 11) {
			return nil
		}
	}
	return errors.New("静态 IP 组合需要 sing-box 1.11 或更高版本")
}

// ValidateTargetCompatibility checks both the inbound and running kernel version.
func ValidateTargetCompatibility(k model.NodeKernel, inbound model.NodeInbound) error {
	version := k.Version
	if version == "latest" && k.InstalledVersion != "" {
		version = k.InstalledVersion
	}
	if err := ValidateKernelVersion(k.KernelType, version); err != nil {
		return err
	}
	return ValidateInboundCompatibility(k.KernelType, inbound)
}
