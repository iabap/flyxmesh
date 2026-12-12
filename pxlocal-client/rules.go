package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"net/url"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"
)

// legacyRecommendedRules is kept only to detect untouched default configs from
// earlier versions during automatic migration so hardcoded rules are dropped.
const legacyRecommendedRules = `*.github.com
*.githubusercontent.com
*.githubassets.com
*.npmjs.org
*.docker.com
*.docker.io
*.openai.com
*.chatgpt.com
*.anthropic.com
*.claude.ai
*.google.com
*.gstatic.com
*.googleapis.com
*.youtube.com
*.googlevideo.com
*.telegram.org
*.wikipedia.org
*.oaistatic.com
*.oaiusercontent.com
*.googleusercontent.com
*.accounts.google.com
*.ytimg.com
*.ggpht.com
*.youtu.be
*.x.com
*.twitter.com
*.twimg.com
*.reddit.com
*.redd.it
*.redditstatic.com
*.discord.com
*.discord.gg
*.discordapp.com
*.discordapp.net
*.cloudflare.com
*.cursor.com
*.cursor.sh
*.vercel.com
*.vercel.app
*.huggingface.co
*.hf.co
*.perplexity.ai
*.x.ai
*.grok.com
*.t.me
*.notion.so
*.notion.site
*.stackoverflow.com
*.sstatic.net
*.medium.com
*.ghcr.io
*.gcr.io
*.k8s.io
*.pypi.org
*.pythonhosted.org
*.golang.org
*.go.dev
*.pkg.go.dev
*.rust-lang.org
*.crates.io
*.brew.sh
*.ip.sb
*.ipinfo.io`

// RuleText is retained for migrating older pxlocal.json and importing legacy rules.json files.
type RuleText struct {
	Proxy    string `json:"proxy_text"`
	Direct   string `json:"direct_text"`
	Fallback string `json:"fallback,omitempty"`
}

type CustomRule struct {
	ID      string `json:"id"`
	Type    string `json:"type"`
	Value   string `json:"value"`
	Action  string `json:"action"`
	Target  string `json:"target,omitempty"`
	Enabled bool   `json:"enabled"`
}

type compiledRule struct {
	kind   string
	value  string
	prefix netip.Prefix
	action string
	target string
	geo    *xrayGeoMatch
	source string // "custom" or "feed"
	id     string
}

type rules struct {
	custom          []compiledRule
	feed            []compiledRule
	defaultAction   string
	fallbackFromSub bool
	feedTarget      string
	feedID          string
}

type ruleDecision struct {
	Action  string // "proxy", "direct", "reject"
	Target  string
	Rule    string
	Private netip.Addr
	match   compiledRule
	feedID  string
}

func validRuleFallback(fallback string) bool {
	return fallback == "" || fallback == "auto" || fallback == "direct" || fallback == "proxy"
}

func normalizeRuleType(kind string) string {
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "domain_suffix", "domain-suffix", "suffix":
		return "domain_suffix"
	case "domain", "full":
		return "domain"
	case "domain_keyword", "domain-keyword", "keyword":
		return "domain_keyword"
	case "ip_cidr", "ip-cidr", "ip-cidr6", "cidr", "ip":
		return "ip_cidr"
	case "process_name", "process-name", "process":
		return "process_name"
	}
	return ""
}

func normalizeRuleAction(action string) string {
	switch strings.ToLower(strings.TrimSpace(action)) {
	case "proxy", "代理":
		return "proxy"
	case "direct", "直连":
		return "direct"
	case "reject", "block", "拒绝":
		return "reject"
	}
	return ""
}

func clashRuleTypeName(kind string, value string) string {
	switch kind {
	case "domain_suffix":
		return "DOMAIN-SUFFIX"
	case "domain":
		return "DOMAIN"
	case "domain_keyword":
		return "DOMAIN-KEYWORD"
	case "process_name":
		return "PROCESS-NAME"
	case "ip_cidr":
		if p, err := netip.ParsePrefix(value); err == nil && p.Addr().Is6() {
			return "IP-CIDR6"
		}
		return "IP-CIDR"
	}
	return strings.ToUpper(kind)
}

func extractDomainInput(raw string) string {
	text := strings.TrimSpace(raw)
	if strings.Contains(text, "://") {
		if u, err := url.Parse(text); err == nil && u.Hostname() != "" {
			text = u.Hostname()
		}
	} else if slash := strings.IndexByte(text, '/'); slash >= 0 {
		text = text[:slash]
	}
	// Strip optional :port on non-IPv6 host input.
	if !strings.HasPrefix(text, "[") && strings.Count(text, ":") == 1 {
		text, _, _ = strings.Cut(text, ":")
	}
	return canonicalHost(text)
}

func validProcessName(name string) bool {
	return name != "" && name != "." && name != ".." && utf8.ValidString(name) &&
		utf8.RuneCountInString(name) <= 128 && !strings.ContainsAny(name, "/\\,:") &&
		!strings.ContainsFunc(name, unicode.IsControl)
}

func (r *CustomRule) normalize() error {
	r.Type = normalizeRuleType(r.Type)
	if r.Type == "" {
		return errors.New("规则类型无效（支持域名后缀、完整域名、域名关键词、IP/CIDR、应用进程）")
	}
	r.Action = normalizeRuleAction(r.Action)
	if r.Action == "" {
		return errors.New("规则动作无效（支持走代理、直连、拒绝）")
	}
	if r.Action != "proxy" {
		r.Target = ""
	} else {
		if !utf8.ValidString(r.Target) || strings.ContainsAny(r.Target, ",") || strings.ContainsFunc(r.Target, unicode.IsControl) {
			return errors.New("指定策略组或出口不能包含逗号或控制字符")
		}
		r.Target = strings.TrimSpace(r.Target)
		if utf8.RuneCountInString(r.Target) > 128 {
			return errors.New("指定策略组或出口不能超过 128 个字符")
		}
	}
	raw := strings.TrimSpace(r.Value)
	if raw == "" {
		return errors.New("请填写规则匹配内容")
	}
	switch r.Type {
	case "domain_suffix":
		host := extractDomainInput(raw)
		host = strings.TrimPrefix(host, "*.")
		host = strings.TrimPrefix(host, ".")
		if _, err := netip.ParseAddr(host); err == nil {
			return errors.New("IP 地址请选择「IP / CIDR」类型")
		}
		if !validHost(host) {
			return fmt.Errorf("域名后缀格式无效：%s", raw)
		}
		r.Value = host
	case "domain":
		host := extractDomainInput(raw)
		if _, err := netip.ParseAddr(host); err == nil {
			return errors.New("IP 地址请选择「IP / CIDR」类型")
		}
		if !validHost(host) {
			return fmt.Errorf("域名格式无效：%s", raw)
		}
		r.Value = host
	case "domain_keyword":
		kw := strings.ToLower(raw)
		if len(kw) > 128 || strings.ContainsAny(kw, " \t\r\n,/") {
			return fmt.Errorf("域名关键词不能包含空格、逗号或斜杠：%s", raw)
		}
		r.Value = kw
	case "process_name":
		if !validProcessName(raw) || strings.ContainsFunc(r.Value, unicode.IsControl) {
			return errors.New("请输入 1–128 个字符的应用进程名，不含路径、逗号或控制字符")
		}
		r.Value = raw
	case "ip_cidr":
		text := strings.Trim(raw, "[]")
		if prefix, err := netip.ParsePrefix(text); err == nil && prefix.Addr().Zone() == "" {
			r.Value = prefix.Masked().String()
		} else if addr, err := netip.ParseAddr(text); err == nil && addr.Zone() == "" {
			addr = addr.Unmap()
			r.Value = netip.PrefixFrom(addr, addr.BitLen()).String()
		} else {
			return fmt.Errorf("IP 或 CIDR 格式无效：%s", raw)
		}
	}
	return nil
}

func compileCustomRule(r CustomRule, source string) (compiledRule, error) {
	if err := r.normalize(); err != nil {
		return compiledRule{}, err
	}
	item := compiledRule{kind: r.Type, value: r.Value, action: r.Action, target: r.Target, source: source, id: r.ID}
	if r.Type == "ip_cidr" {
		prefix, err := netip.ParsePrefix(r.Value)
		if err != nil {
			return compiledRule{}, err
		}
		item.prefix = prefix.Masked()
	}
	return item, nil
}

func compileRules(custom []CustomRule, feed []compiledRule, fallback, feedDefault string, targets ...map[string]bool) (rules, error) {
	if !validRuleFallback(fallback) {
		return rules{}, errors.New("未命中规则时的策略无效（使用 auto、direct 或 proxy）")
	}
	compiledCustom := make([]compiledRule, 0, len(custom))
	for i, rule := range custom {
		if !rule.Enabled || normalizeRuleType(rule.Type) == "process_name" {
			continue
		}
		item, err := compileCustomRule(rule, "custom")
		if err != nil {
			return rules{}, fmt.Errorf("第 %d 条自定义规则无效：%w", i+1, err)
		}
		if len(targets) != 0 {
			item.target = customProxyTarget(item.target, "", targets)
		}
		compiledCustom = append(compiledCustom, item)
	}
	return rules{
		custom: compiledCustom, feed: feed,
		defaultAction:   effectiveRuleFallback(fallback, feedDefault),
		fallbackFromSub: (fallback == "" || fallback == "auto") && feedDefault != "",
	}, nil
}

func effectiveRuleFallback(fallback, feedDefault string) string {
	if fallback == "proxy" || fallback == "direct" {
		return fallback
	}
	if feedDefault == "proxy" || feedDefault == "reject" {
		return feedDefault
	}
	return "direct"
}

func customProxyTarget(target, fallback string, targets []map[string]bool) string {
	if target != "" && len(targets) != 0 && targets[0][target] {
		return target
	}
	return fallback
}

func localCustomRulesEqual(a, b []CustomRule) bool {
	if slices.Equal(a, b) {
		return true
	}
	processRule := func(rule CustomRule) bool { return rule.Type == "process_name" }
	return slices.Equal(slices.DeleteFunc(slices.Clone(a), processRule), slices.DeleteFunc(slices.Clone(b), processRule))
}

func (r compiledRule) matches(host string, addresses []netip.Addr) bool {
	if r.geo != nil {
		return r.geo.matches(host, addresses)
	}
	switch r.kind {
	case "domain":
		return host == r.value
	case "domain_suffix":
		if _, err := netip.ParseAddr(host); err == nil {
			return false
		}
		return host == r.value || strings.HasSuffix(host, "."+r.value)
	case "domain_keyword":
		if _, err := netip.ParseAddr(host); err == nil {
			return false
		}
		return strings.Contains(host, r.value)
	case "ip_cidr":
		for _, addr := range addresses {
			if r.prefix.Contains(addr) || r.prefix.Contains(addr.Unmap()) {
				return true
			}
		}
	}
	return false
}

func (r compiledRule) label() string {
	prefix := "订阅"
	if r.source == "custom" {
		prefix = "自定义"
	}
	return prefix + " · " + clashRuleTypeName(r.kind, r.value) + " · " + r.value
}

func (r rules) decision(mode, host string, addresses []netip.Addr) ruleDecision {
	for _, address := range addresses {
		if privateAddress(address) {
			return ruleDecision{Action: "direct", Rule: "局域网保护", Private: address}
		}
	}
	if host == "localhost" || strings.HasSuffix(host, ".localhost") || host == "local" || strings.HasSuffix(host, ".local") {
		return ruleDecision{Action: "direct", Rule: "局域网保护"}
	}
	switch mode {
	case "global":
		return ruleDecision{Action: "proxy", Rule: "全局代理"}
	case "direct":
		return ruleDecision{Action: "direct", Rule: "全局直连"}
	case "rule":
		for _, item := range r.custom {
			if item.matches(host, addresses) {
				return ruleDecision{Action: item.action, Target: item.target, Rule: item.label(), match: item}
			}
		}
		for _, item := range r.feed {
			if item.matches(host, addresses) {
				return ruleDecision{Action: item.action, Target: item.target, Rule: item.label(), match: item, feedID: r.feedID}
			}
		}
		switch r.defaultAction {
		case "reject":
			return ruleDecision{Action: "reject", Rule: "订阅兜底 · 默认拒绝"}
		case "proxy":
			if r.fallbackFromSub {
				return ruleDecision{Action: "proxy", Rule: "订阅兜底 · 默认代理"}
			}
			return ruleDecision{Action: "proxy", Rule: "未命中默认代理"}
		}
		if r.fallbackFromSub {
			return ruleDecision{Action: "direct", Rule: "订阅兜底 · 默认直连"}
		}
		return ruleDecision{Action: "direct", Rule: "未命中默认直连"}
	default:
		return ruleDecision{Action: "direct", Rule: "全局直连"}
	}
}

func canonicalHost(host string) string {
	return strings.ToLower(strings.TrimSuffix(strings.Trim(host, "[]"), "."))
}

func validHost(host string) bool {
	if addr, err := netip.ParseAddr(host); err == nil {
		return addr.Zone() == ""
	}
	if len(host) == 0 || len(host) > 253 {
		return false
	}
	for _, label := range strings.Split(host, ".") {
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for _, c := range label {
			if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
				return false
			}
		}
	}
	return true
}

func privateAddress(addr netip.Addr) bool {
	addr = addr.Unmap()
	return addr.IsPrivate() || addr.IsLoopback() || addr.IsLinkLocalUnicast() || addr.IsUnspecified()
}

// parseBatchRules parses user-pasted lines or JSON (new custom_rules export or
// legacy rules.json) into normalized CustomRule entries.
func parseBatchRules(raw, defaultAction string) ([]CustomRule, int, error) {
	if defaultAction = normalizeRuleAction(defaultAction); defaultAction == "" {
		defaultAction = "proxy"
	}
	text := strings.TrimSpace(strings.TrimPrefix(raw, "\ufeff"))
	if text == "" {
		return nil, 0, errors.New("请输入要添加的规则内容")
	}
	if strings.HasPrefix(text, "{") || strings.HasPrefix(text, "[") {
		if imported, skipped, ok, err := parseJSONRules(text); ok {
			return imported, skipped, err
		}
	}
	return parseLineRules(text, defaultAction)
}

func parseJSONRules(text string) ([]CustomRule, int, bool, error) {
	var list []CustomRule
	if strings.HasPrefix(text, "[") {
		if err := json.Unmarshal([]byte(text), &list); err != nil {
			return nil, 0, true, errors.New("规则 JSON 数组格式无效")
		}
		return normalizeRuleBatch(list)
	}
	var payload struct {
		CustomRules []CustomRule `json:"custom_rules"`
		ProxyText   *string      `json:"proxy_text"`
		DirectText  *string      `json:"direct_text"`
	}
	if err := json.Unmarshal([]byte(text), &payload); err != nil {
		return nil, 0, true, errors.New("规则 JSON 格式无效")
	}
	if payload.CustomRules != nil {
		return normalizeRuleBatch(payload.CustomRules)
	}
	if payload.ProxyText != nil || payload.DirectText != nil {
		var combined []CustomRule
		var skipped int
		if payload.DirectText != nil && strings.TrimSpace(*payload.DirectText) != "" {
			items, s, err := parseLineRules(*payload.DirectText, "direct")
			if err != nil {
				return nil, 0, true, err
			}
			combined = append(combined, items...)
			skipped += s
		}
		if payload.ProxyText != nil && strings.TrimSpace(*payload.ProxyText) != "" {
			items, s, err := parseLineRules(*payload.ProxyText, "proxy")
			if err != nil {
				return nil, 0, true, err
			}
			combined = append(combined, items...)
			skipped += s
		}
		return combined, skipped, true, nil
	}
	return nil, 0, false, nil
}

func normalizeRuleBatch(list []CustomRule) ([]CustomRule, int, bool, error) {
	out := make([]CustomRule, 0, len(list))
	skipped := 0
	for i, r := range list {
		if r.ID == "" {
			r.ID = uniqueID()
		}
		if err := r.normalize(); err != nil {
			return nil, 0, true, fmt.Errorf("第 %d 条规则无效：%w", i+1, err)
		}
		out = append(out, r)
	}
	return out, skipped, true, nil
}

func parseLineRules(text, defaultAction string) ([]CustomRule, int, error) {
	var out []CustomRule
	skipped := 0
	for i, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(strings.TrimPrefix(line, "\ufeff"))
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") || strings.HasPrefix(line, "!") || strings.HasPrefix(line, "[") {
			continue
		}
		line = strings.TrimSpace(strings.TrimPrefix(line, "- "))
		line = strings.Trim(line, `"'`)
		if line == "" {
			continue
		}
		// Try Clash comma-separated rule syntax first: TYPE,VALUE,TARGET[,options]
		if strings.Contains(line, ",") {
			rule, ok := parseClashCustomRule(line, defaultAction)
			if ok {
				out = append(out, rule)
			} else {
				skipped++
			}
			continue
		}
		// Strip inline comments and handle SwitchyOmega or plain domain/IP lines.
		words := strings.Fields(strings.SplitN(line, "#", 2)[0])
		if len(words) == 0 {
			continue
		}
		if strings.EqualFold(strings.Join(words, ""), "@withresult") || len(words) == 2 && words[0] == "*" && strings.EqualFold(words[1], "+direct") {
			continue
		}
		action := defaultAction
		if len(words) == 2 {
			switch strings.ToLower(words[1]) {
			case "+direct":
				action = "direct"
			case "+proxy":
				action = "proxy"
			case "+reject":
				action = "reject"
			default:
				return nil, skipped, fmt.Errorf("第 %d 行动作无效（支持 +proxy、+direct、+reject）", i+1)
			}
		} else if len(words) != 1 {
			return nil, skipped, fmt.Errorf("第 %d 行规则格式错误", i+1)
		}
		raw := words[0]
		kind := "domain"
		if _, err := netip.ParsePrefix(strings.Trim(raw, "[]")); err == nil {
			kind = "ip_cidr"
		} else if _, err := netip.ParseAddr(strings.Trim(raw, "[]")); err == nil {
			kind = "ip_cidr"
		} else if strings.HasPrefix(raw, "*.") || strings.HasPrefix(raw, ".") {
			kind = "domain_suffix"
		}
		rule := CustomRule{ID: uniqueID(), Type: kind, Value: raw, Action: action, Enabled: true}
		if err := rule.normalize(); err != nil {
			return nil, skipped, fmt.Errorf("第 %d 行：%w", i+1, err)
		}
		out = append(out, rule)
	}
	return out, skipped, nil
}

func parseClashCustomRule(line, defaultAction string) (CustomRule, bool) {
	parts := strings.Split(line, ",")
	if len(parts) < 2 {
		return CustomRule{}, false
	}
	kind := normalizeRuleType(parts[0])
	if kind == "" {
		return CustomRule{}, false
	}
	value := strings.TrimSpace(parts[1])
	action := defaultAction
	if len(parts) >= 3 && strings.TrimSpace(parts[2]) != "" {
		target := strings.TrimSpace(parts[2])
		switch {
		case clashReject(target):
			action = "reject"
		case clashDirect(target):
			action = "direct"
		default:
			action = "proxy"
		}
	}
	rule := CustomRule{ID: uniqueID(), Type: kind, Value: value, Action: action, Enabled: true}
	if err := rule.normalize(); err != nil {
		return CustomRule{}, false
	}
	return rule, true
}

func dedupeAppendRules(existing, incoming []CustomRule) ([]CustomRule, int, int) {
	type key struct{ kind, value string }
	seen := make(map[key]bool, len(existing))
	for _, r := range existing {
		seen[key{r.Type, r.Value}] = true
	}
	out := append([]CustomRule{}, existing...)
	added, skipped := 0, 0
	for _, r := range incoming {
		k := key{r.Type, r.Value}
		if seen[k] {
			skipped++
			continue
		}
		seen[k] = true
		if r.ID == "" {
			r.ID = uniqueID()
		}
		out = append(out, r)
		added++
	}
	return out, added, skipped
}

type customRuleImportResult struct {
	Added   int `json:"added"`
	Skipped int `json:"skipped"`
}

func (a *app) importCustomRules(text, defaultAction string) (customRuleImportResult, error) {
	incoming, parseSkipped, err := parseBatchRules(text, defaultAction)
	if err != nil {
		return customRuleImportResult{}, err
	}
	if len(incoming) == 0 {
		return customRuleImportResult{}, errors.New("未解析到可导入的规则")
	}
	var result customRuleImportResult
	err = a.update(func(c *Config) error {
		merged, added, dupSkipped := dedupeAppendRules(c.CustomRules, incoming)
		c.CustomRules = merged
		result = customRuleImportResult{Added: added, Skipped: parseSkipped + dupSkipped}
		return nil
	})
	return result, err
}

func migrateLegacyRuleText(legacy RuleText) ([]CustomRule, string) {
	if strings.TrimSpace(legacy.Proxy) == strings.TrimSpace(legacyRecommendedRules) &&
		strings.TrimSpace(legacy.Direct) == "" &&
		(legacy.Fallback == "" || legacy.Fallback == "direct") {
		return []CustomRule{}, ""
	}
	var out []CustomRule
	if strings.TrimSpace(legacy.Direct) != "" {
		if items, _, err := parseLineRules(legacy.Direct, "direct"); err == nil {
			out = append(out, items...)
		}
	}
	if strings.TrimSpace(legacy.Proxy) != "" {
		if items, _, err := parseLineRules(legacy.Proxy, "proxy"); err == nil {
			out, _, _ = dedupeAppendRules(out, items)
		}
	}
	fallback := ""
	if legacy.Fallback == "proxy" || legacy.Fallback == "direct" {
		fallback = legacy.Fallback
	}
	return out, fallback
}
