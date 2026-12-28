package main

import (
	"context"
	"errors"
	"net/netip"
	"net/url"
	"slices"
	"strings"
	"time"
	"unicode"
)

const defaultDelayURL = "https://www.gstatic.com/generate_204"

func effectiveDelayURL(raw string) string {
	if raw == "" {
		return defaultDelayURL
	}
	return raw
}

func normalizeDelayURL(raw string) (string, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return "", nil
	}
	target, err := customSiteTarget(raw)
	if err != nil || len(target.url) > 2048 || !strings.Contains(raw, "://") || strings.Contains(raw, "\\") ||
		strings.IndexFunc(raw, func(c rune) bool { return unicode.IsSpace(c) || unicode.IsControl(c) }) >= 0 ||
		strings.HasSuffix(target.name, ".lan") || target.name == "home.arpa" || strings.HasSuffix(target.name, ".home.arpa") {
		return "", errors.New("测速地址须为不含凭据的公网 HTTP 或 HTTPS 网址")
	}
	return target.url, nil
}

// Check custom targets at request time too. The selected core may use its own resolver.
func resolveDelayHost(ctx context.Context, raw string) (netip.Addr, error) {
	if raw == "" || raw == defaultDelayURL {
		return netip.Addr{}, nil
	}
	u, err := url.Parse(raw)
	if err != nil {
		return netip.Addr{}, err
	}
	host := u.Hostname()
	invalid := errors.New("测速地址未解析到有效的公网 IP")
	if address, err := netip.ParseAddr(host); err == nil {
		if publicProbeAddress(address) {
			return address.Unmap(), nil
		}
		return netip.Addr{}, invalid
	}
	ctx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()
	addresses, err := siteLookup(ctx, "ip", host+".")
	if err != nil || len(addresses) == 0 {
		// Blocked or corporate-local resolvers often fail on overseas test domains; let the proxy resolve remotely.
		return netip.Addr{}, nil
	}
	if slices.ContainsFunc(addresses, func(addr netip.Addr) bool { return !publicProbeAddress(addr) }) {
		return netip.Addr{}, invalid
	}
	for _, address := range addresses {
		if address.Unmap().Is4() {
			return address.Unmap(), nil
		}
	}
	return addresses[0], nil
}
