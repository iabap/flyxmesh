package main

import (
	"encoding/binary"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

type xrayGeoAssets struct {
	Geosite bool `json:"geosite"`
	Geoip   bool `json:"geoip"`
}

var xrayRuleSetAliases = map[string]string{
	"site-private": "geosite:private", "private": "geosite:private",
	"ip-private": "geoip:private", "lancidr": "geoip:private",
	"site-category-ads-all": "geosite:category-ads-all", "reject": "geosite:category-ads-all", "ads": "geosite:category-ads-all",
	"site-openai": "geosite:openai", "openai": "geosite:openai",
	"site-anthropic": "geosite:anthropic", "anthropic": "geosite:anthropic", "claude": "geosite:anthropic",
	"site-google": "geosite:google", "google": "geosite:google",
	"site-gemini": "geosite:google-gemini", "google-gemini": "geosite:google-gemini",
	"site-youtube": "geosite:youtube", "youtube": "geosite:youtube",
	"site-netflix": "geosite:netflix", "netflix": "geosite:netflix",
	"site-disney": "geosite:disney", "disney": "geosite:disney",
	"site-github": "geosite:github", "github": "geosite:github",
	"site-telegram": "geosite:telegram", "telegram": "geosite:telegram",
	"ip-telegram": "geoip:telegram", "telegramcidr": "geoip:telegram",
	"site-apple": "geosite:apple", "apple": "geosite:apple",
	"site-microsoft": "geosite:microsoft", "microsoft": "geosite:microsoft",
	"site-cn": "geosite:cn", "cn": "geosite:cn", "china": "geosite:cn",
	"ip-cn": "geoip:cn", "cncidr": "geoip:cn",
	"site-geolocation-!cn": "geosite:geolocation-!cn", "gfw": "geosite:geolocation-!cn", "proxy": "geosite:geolocation-!cn",
	"site-steam": "geosite:steam", "steam": "geosite:steam",
	"site-twitter": "geosite:twitter", "twitter": "geosite:twitter",
	"site-discord": "geosite:discord", "discord": "geosite:discord",
}

func clashRuleSetToXray(payload string, hasGeosite, hasGeoip bool) (key, val string, ok bool) {
	value := xrayRuleSetAliases[strings.ToLower(strings.TrimSpace(payload))]
	switch {
	case hasGeosite && strings.HasPrefix(value, "geosite:"):
		return "domain", value, true
	case hasGeoip && strings.HasPrefix(value, "geoip:"):
		return "ip", value, true
	default:
		return "", "", false
	}
}

func xrayGeoReference(kind, value string) (string, bool) {
	value = strings.ToLower(value)
	reference := strings.ToLower(kind) + ":" + value
	switch kind {
	case "GEOSITE", "GEOIP":
		if kind == "GEOIP" && len(value) == 2 && value[0] >= 'a' && value[0] <= 'z' && value[1] >= 'a' && value[1] <= 'z' {
			return reference, true
		}
		for _, allowed := range xrayRuleSetAliases {
			if reference == allowed {
				return reference, true
			}
		}
	case "RULE-SET":
		_, reference, ok := clashRuleSetToXray(value, true, true)
		return reference, ok
	}
	return "", false
}

type xrayGeoData struct {
	dir     string
	assets  xrayGeoAssets
	entries map[string]map[string][]byte
	matches map[string]*xrayGeoMatch
}

type xrayGeoMatch struct {
	domains []xrayGeoDomain
	cidrs   []netip.Prefix
	reverse bool
}

type xrayGeoDomain struct {
	kind  uint64
	value string
	regex *regexp.Regexp
}

func (data *xrayGeoData) lookup(reference string) *xrayGeoMatch {
	if result, cached := data.matches[reference]; cached {
		return result
	}
	kind, label, _ := strings.Cut(reference, ":")
	if kind == "geosite" && !data.assets.Geosite || kind == "geoip" && !data.assets.Geoip {
		return nil
	}
	entries, loaded := data.entries[kind]
	if !loaded {
		entries = readXrayGeoEntries(filepath.Join(data.dir, kind+".dat"))
		data.entries[kind] = entries
	}
	result := parseXrayGeoMatch(kind, entries[label])
	data.matches[reference] = result
	return result
}

// Both Xray lists store entries in field 1. Their entries share the code
// (field 1) and matching items (field 2). Keep the encoded entries until used.
func readXrayGeoEntries(path string) map[string][]byte {
	const maxSize = 64 << 20
	file, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer file.Close()
	content, err := io.ReadAll(io.LimitReader(file, maxSize+1))
	if err != nil || len(content) > maxSize {
		return nil
	}
	entries := make(map[string][]byte)
	if !xrayGeoFields(content, func(field int, raw []byte, _ uint64) {
		if field != 1 || raw == nil {
			return
		}
		var code string
		if xrayGeoFields(raw, func(field int, raw []byte, _ uint64) {
			if field == 1 {
				code = strings.ToLower(string(raw))
			}
		}) && code != "" {
			entries[code] = raw
		}
	}) {
		return nil
	}
	return entries
}

func parseXrayGeoMatch(kind string, entry []byte) *xrayGeoMatch {
	if entry == nil {
		return nil
	}
	result := &xrayGeoMatch{}
	xrayGeoFields(entry, func(field int, raw []byte, number uint64) {
		if kind == "geoip" && field == 3 {
			result.reverse = number != 0
		}
		if field != 2 || raw == nil {
			return
		}
		var value []byte
		var option uint64
		if !xrayGeoFields(raw, func(field int, raw []byte, number uint64) {
			switch {
			case kind == "geosite" && field == 1, kind == "geoip" && field == 2:
				option = number
			case kind == "geosite" && field == 2, kind == "geoip" && field == 1:
				value = raw
			}
		}) {
			return
		}
		if kind == "geoip" {
			if addr, ok := netip.AddrFromSlice(value); ok && option <= uint64(addr.BitLen()) {
				result.cidrs = append(result.cidrs, netip.PrefixFrom(addr, int(option)).Masked())
			}
			return
		}
		domain := xrayGeoDomain{kind: option, value: string(value)}
		if option == 1 {
			domain.regex, _ = regexp.Compile(domain.value)
		}
		if domain.value != "" {
			result.domains = append(result.domains, domain)
		}
	})
	return result
}

// The geodata messages use protobuf varints and length-delimited fields.
func xrayGeoFields(body []byte, visit func(field int, raw []byte, number uint64)) bool {
	for len(body) != 0 {
		tag, size := binary.Uvarint(body)
		if size <= 0 || tag>>3 == 0 {
			return false
		}
		body = body[size:]
		value, size := binary.Uvarint(body)
		if size <= 0 {
			return false
		}
		body = body[size:]
		field := int(tag >> 3)
		switch tag & 7 {
		case 0:
			visit(field, nil, value)
		case 2:
			if value > uint64(len(body)) {
				return false
			}
			visit(field, body[:int(value)], 0)
			body = body[int(value):]
		default:
			return false
		}
	}
	return true
}

func (m *xrayGeoMatch) matches(host string, addresses []netip.Addr) bool {
	for _, addr := range addresses {
		if len(m.cidrs) != 0 && m.reverse != slices.ContainsFunc(m.cidrs, func(prefix netip.Prefix) bool {
			return prefix.Contains(addr) || prefix.Contains(addr.Unmap())
		}) {
			return true
		}
	}
	if _, err := netip.ParseAddr(host); err == nil {
		return false
	}
	for _, domain := range m.domains {
		switch domain.kind {
		case 0:
			if strings.Contains(host, domain.value) {
				return true
			}
		case 1:
			if domain.regex != nil && domain.regex.MatchString(host) {
				return true
			}
		case 2:
			if host == domain.value || strings.HasSuffix(host, "."+domain.value) {
				return true
			}
		case 3:
			if host == domain.value {
				return true
			}
		}
	}
	return false
}
