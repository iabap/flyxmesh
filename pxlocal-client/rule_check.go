package main

import (
	"errors"
	"net/netip"
	"strings"
)

// Return only saved rule IDs. Never resolve DNS, open a connection, or return
// input paths and credentials. The UI retains the original list priorities.
type ruleCheckResult struct {
	Host    string   `json:"host"`
	Local   bool     `json:"local"`
	Matches []string `json:"matches"`
}

func checkCustomRules(input string, custom []CustomRule) (ruleCheckResult, error) {
	raw := strings.TrimSpace(input)
	host := canonicalHost(raw)
	addr, err := netip.ParseAddr(host)
	bracketed := strings.ContainsAny(raw, "[]")
	if !validHost(host) || (err != nil && strings.Trim(host, "0123456789.") == "") ||
		(bracketed && (!addr.Is6() || strings.ToLower(raw) != "["+host+"]")) {
		return ruleCheckResult{}, errors.New("请输入单个域名或 IP 地址")
	}
	result := ruleCheckResult{
		Host: host, Matches: []string{},
		Local: host == "localhost" || strings.HasSuffix(host, ".localhost") || host == "local" || strings.HasSuffix(host, ".local"),
	}
	var addresses []netip.Addr
	if err == nil {
		addresses = []netip.Addr{addr}
		result.Local = privateAddress(addr)
	}
	for _, item := range custom {
		if rule, err := compileCustomRule(item, "custom"); err == nil && rule.matches(host, addresses) {
			result.Matches = append(result.Matches, item.ID)
		}
	}
	return result, nil
}
