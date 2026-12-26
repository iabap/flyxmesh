package kernel

import (
	"fmt"
	"net/netip"
	"sort"
	"strings"
)

// SubscriptionRouting is the built-in routing editor's portable configuration.
// A missing routing object keeps the original subscription rules. The three
// exception lists are stored as entered so comments survive a round trip.
type SubscriptionRouting struct {
	Platform        string              `json:"platform,omitempty"`
	SingboxVersion  string              `json:"singboxVersion,omitempty"`
	TUN             string              `json:"tun,omitempty"`
	IPv6            string              `json:"ipv6,omitempty"`
	LocalTransport  string              `json:"localTransport,omitempty"`
	RemoteTransport string              `json:"remoteTransport,omitempty"`
	ParallelDNS     bool                `json:"parallelDns,omitempty"`
	IntranetDNS     string              `json:"intranetDns,omitempty"`
	IntranetDomains string              `json:"intranetDomains,omitempty"`
	ClashAPIPort    int                 `json:"clashApiPort,omitempty"`
	Tailscale       bool                `json:"tailscale,omitempty"`
	Mode            string              `json:"mode"`
	Services        map[string]string   `json:"services,omitempty"`
	Direct          string              `json:"direct,omitempty"`
	Proxy           string              `json:"proxy,omitempty"`
	Reject          string              `json:"reject,omitempty"`
	LocalDNS        string              `json:"localDns,omitempty"`
	RemoteDNS       string              `json:"remoteDns,omitempty"`
	ProxyIPv4Only   bool                `json:"proxyIPv4Only,omitempty"`
	ResolveCN       bool                `json:"resolveCN,omitempty"`
	InlineOnly      bool                `json:"inlineOnly,omitempty"`
	Libraries       []RoutingLibraryRef `json:"libraries,omitempty"`
	GFWLibraryID    int64               `json:"gfwLibraryId,omitempty"`
	snapshots       map[int64]LibrarySnapshot
}

type routingPlan struct {
	steps     []ruleStep
	selectors []serviceSelector
	final     string
}

type serviceSelector struct{ name, preferred string }

type routingMatch struct {
	kind, value string
}

func (m routingMatch) native(target string) string {
	return builderNativeRule(TemplateBuilderRule{Type: m.kind, Value: m.value, Target: target})
}

func (o SubOptions) finalTarget() string {
	if o.plan != nil {
		return o.plan.final
	}
	return ruleFinalGroup
}

// These literals also work in clients that import only simple subscription
// rules. Larger, changing lists remain native rule providers on capable clients.
var lanDomains = suffixes("localhost local lan localdomain home.arpa internal intranet arpa msftconnecttest.com msftncsi.com captive.apple.com connectivitycheck.gstatic.com")
var lanNetworks = networks("0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 ::/128 ::1/128 fc00::/7 fe80::/10 198.18.0.0/15 224.0.0.0/4 255.255.255.255/32 ff00::/8")

// Keep first-party app, image and video hosts together. Do not use keyword
// matches ("jd", "douyin"...) or classify overseas TikTok as Douyin.
var domesticMatches = suffixes(`
	cn baidu.com bdstatic.com baidubce.com baidupcs.com
	qq.com weixin.com wechat.com gtimg.com tenpay.com tencent.com
	taobao.com tmall.com alipay.com alipayobjects.com aliyun.com alicdn.com
	tbcdn.com taobao.org taobao.net taobaocdn.com taotian.com tbcache.com tburl.in
	alipaydns.com aliimg.com alimebot.com etao.com koubei.com
	amap.com autonavi.com
	jd.com jd-app.com 360buy.com 360buyimg.com jingdong.com jdcdn.com jdcache.com
	jdpay.com jdl.com jddj.com jdcloudcdn.com jdcloudcdn.net jdcloudstatic.com
	douyin.com douyinvod.com douyincdn.com douyinpic.com douyinstatic.com
	douyinliving.com douyinfe.com douyinec.com douyinpay.com iesdouyin.com
	idouyinvod.com idouyinpic.com idouyinstatic.com idouyinliving.com
	amemv.com snssdk.com byteimg.com bytecdn.com bytegoofy.com bytefcdn.com
	bytedance.com zijieapi.com zijiecdn.com pstatp.com toutiao.com toutiaoimg.com
	toutiaocdn.com ixigua.com ixiguavideo.com jinritemai.com
	bilibili.com bilivideo.com bilivideo.net hdslb.com biliapi.net b23.tv
	zhihu.com zhimg.com sina.com weibo.com 163.com 126.com
	meituan.com dianping.com meituan.net
	ele.me ele.to eleme.io elemecdn.com elenet.me fengniaojipei.net doservice.com
	xiaohongshu.com xhscdn.com
	youku.com ykimg.com iqiyi.com qiyi.com qiyipic.com kuaishou.com gifshow.com
	pinduoduo.com yangkeduo.com pddpic.com ctrip.com
`)

var serviceDomains = map[string]string{
	"ads":       "doubleclick.net googlesyndication.com googleadservices.com",
	"ai":        "openai.com chatgpt.com oaistatic.com oaiusercontent.com anthropic.com claude.ai claude.com gemini.google.com aistudio.google.com generativelanguage.googleapis.com x.ai grok.com perplexity.ai cursor.sh cursor.com poe.com copilot.microsoft.com notebooklm.google.com labs.google mistral.ai groq.com huggingface.co",
	"github":    "github.com githubusercontent.com githubassets.com github.io ghcr.io",
	"youtube":   "youtube.com youtu.be ytimg.com googlevideo.com youtube-nocookie.com youtubei.googleapis.com",
	"netflix":   "netflix.com netflix.net nflxvideo.net nflximg.net nflxext.com",
	"media":     "disneyplus.com spotify.com scdn.co tiktok.com tiktokcdn.com",
	"telegram":  "telegram.org t.me telegram.me telegra.ph",
	"google":    "google.com googleapis.com googleusercontent.com gstatic.com google.dev",
	"microsoft": "microsoft.com microsoftonline.com office.com live.com outlook.com onedrive.com",
	"apple":     "apple.com icloud.com icloud-content.com mzstatic.com",
	"games":     "steampowered.com steamcommunity.com steamstatic.com epicgames.com",
}

// Keep the editor and every renderer on the same set of service policies.
func routingCategories() []TemplateRuleCategory {
	var out []TemplateRuleCategory
	for _, c := range TemplateRuleCategories() {
		if serviceDomains[c.Key] == "" {
			continue
		}
		if c.Key == "ads" {
			// Lightweight clients treat the classic group name 广告拦截
			// itself as REJECT, even when its first choice is a proxy.
			c.Name = "广告服务"
		}
		out = append(out, c)
	}
	return out
}

func RoutingServices() []RuleGroup {
	var groups []RuleGroup
	for _, c := range routingCategories() {
		groups = append(groups, RuleGroup{Key: c.Key, Name: c.Name})
	}
	return groups
}

func suffixes(domains string) []routingMatch {
	var matches []routingMatch
	for _, domain := range strings.Fields(domains) {
		matches = append(matches, routingMatch{"domain_suffix", domain})
	}
	return matches
}

func networks(cidrs string) []routingMatch {
	var matches []routingMatch
	for _, cidr := range strings.Fields(cidrs) {
		matches = append(matches, routingMatch{"ip_cidr", cidr})
	}
	return matches
}

func parseRoutingMatch(text string) (routingMatch, error) {
	s := strings.ToLower(strings.TrimSpace(text))
	if addr, err := netip.ParseAddr(s); err == nil && addr.Zone() == "" {
		addr = addr.Unmap()
		return routingMatch{"ip_cidr", netip.PrefixFrom(addr, addr.BitLen()).String()}, nil
	}
	if prefix, err := netip.ParsePrefix(s); err == nil && !prefix.Addr().Is4In6() {
		return routingMatch{"ip_cidr", prefix.Masked().String()}, nil
	}
	kind := "domain_suffix"
	if exact, ok := strings.CutPrefix(s, "domain:"); ok {
		s, kind = exact, "domain"
	} else {
		s = strings.TrimPrefix(s, "*.")
	}
	s = strings.TrimSuffix(s, ".")
	if !validBuilderDomain(s) || strings.Trim(s, "0123456789.") == "" {
		return routingMatch{}, fmt.Errorf("请填写域名、IP 或 CIDR，不含网址路径和端口")
	}
	return routingMatch{kind, s}, nil
}

func (m routingMatch) matches(host string, ip netip.Addr) bool {
	switch m.kind {
	case "domain":
		return !ip.IsValid() && host == m.value
	case "domain_suffix":
		return !ip.IsValid() && (host == m.value || strings.HasSuffix(host, "."+m.value))
	case "ip_cidr":
		return ip.IsValid() && netip.MustParsePrefix(m.value).Contains(ip)
	}
	return false
}

func (p *SubscriptionRouting) exceptions() ([]ruleStep, error) {
	var steps []ruleStep
	seen := make(map[routingMatch]string)
	for _, list := range []struct{ text, target, label string }{
		{p.Direct, "DIRECT", "直连"}, {p.Proxy, builderMain, "代理"}, {p.Reject, "REJECT", "拦截"},
	} {
		if len(list.text) > 64<<10 {
			return nil, fmt.Errorf("%s名单不能超过 64 KiB", list.label)
		}
		for i, line := range strings.Split(list.text, "\n") {
			entry, _, _ := strings.Cut(line, "#")
			if strings.TrimSpace(entry) == "" {
				continue
			}
			m, err := parseRoutingMatch(entry)
			if err != nil {
				return nil, fmt.Errorf("%s名单第 %d 行：%w", list.label, i+1, err)
			}
			if prev := seen[m]; prev != "" {
				if prev != list.label {
					return nil, fmt.Errorf("%s名单第 %d 行的 %s 已在%s名单中", list.label, i+1, m.value, prev)
				}
				continue
			}
			if len(seen) >= 500 {
				return nil, fmt.Errorf("自定义分流最多 500 条")
			}
			seen[m] = list.label
			steps = append(steps, ruleStep{source: "custom", target: list.target, matches: []routingMatch{m}})
		}
	}
	// Exact names beat suffixes, narrower subdomains/networks beat parents.
	sort.SliceStable(steps, func(i, j int) bool {
		a, b := steps[i].matches[0], steps[j].matches[0]
		if a.kind != b.kind {
			return a.kind < b.kind
		}
		if a.kind == "ip_cidr" {
			return netip.MustParsePrefix(a.value).Bits() > netip.MustParsePrefix(b.value).Bits()
		}
		return len(a.value) > len(b.value)
	})
	return steps, nil
}

func (p *SubscriptionRouting) compile() (*routingPlan, error) {
	intranet, err := p.validateNative()
	if err != nil {
		return nil, err
	}
	plan := &routingPlan{final: builderMain}
	switch p.Mode {
	case "smart", "proxy":
	case "list", "direct", "gfw":
		plan.final = "DIRECT"
	default:
		return nil, fmt.Errorf("请选择有效的分流模式")
	}
	switch p.LocalDNS {
	case "", "system", "ali", "tencent":
	default:
		return nil, fmt.Errorf("请选择有效的直连 DNS")
	}
	switch p.RemoteDNS {
	case "", "cloudflare", "google", "quad9":
	default:
		return nil, fmt.Errorf("请选择有效的代理 DNS")
	}
	regions := toSet(RegionNames())
	for key, value := range p.Services {
		if serviceDomains[key] == "" || !(value == "proxy" || value == "direct" || value == "reject" || value == "auto" || regions[value]) {
			return nil, fmt.Errorf("服务分类或默认出口无效")
		}
	}
	custom, err := p.exceptions()
	if err != nil {
		return nil, err
	}
	// Keep a single match field per step. Mobile importers only extract
	// simple rules when converting a native profile for another engine.
	if len(intranet) > 0 {
		plan.steps = append(plan.steps, ruleStep{source: "intranet", target: "DIRECT", matches: intranet})
	}
	plan.steps = append(plan.steps,
		ruleStep{source: "lan", target: "DIRECT", matches: lanDomains},
		ruleStep{source: "lan", target: "DIRECT", matches: lanNetworks},
	)
	if !p.InlineOnly {
		plan.steps = append(plan.steps, ruleStep{source: "lan", target: "DIRECT", set: privateRules})
	}
	plan.steps = append(plan.steps, custom...)
	if err := p.validateLibraries(); err != nil {
		return nil, err
	}
	for _, ref := range p.Libraries {
		steps, err := p.librarySteps(ref, "library")
		if err != nil {
			return nil, err
		}
		plan.steps = append(plan.steps, steps...)
	}
	if p.Mode == "proxy" || p.Mode == "direct" {
		return plan, nil
	}
	// A service's remote lists have the same priority as its inline domains.
	for _, category := range routingCategories() {
		key := category.Key
		pick := p.Services[key]
		if pick == "" {
			continue
		}
		target := category.Name
		switch pick {
		case "direct":
			target = "DIRECT"
		case "reject":
			target = "REJECT"
		default:
			if pick == "proxy" {
				pick = builderMain
			} else if pick == "auto" {
				pick = "自动选择"
			}
			plan.selectors = append(plan.selectors, serviceSelector{target, pick})
		}
		if !p.InlineOnly && category.beforeTarget != "" && !(key == "microsoft" && p.Services["github"] != "") {
			plan.steps = append(plan.steps, ruleStep{source: key, target: category.beforeTarget, set: category.before})
		}
		plan.steps = append(plan.steps, ruleStep{source: key, target: target, matches: suffixes(serviceDomains[key])})
		if !p.InlineOnly {
			plan.steps = append(plan.steps, ruleStep{source: key, target: target, set: category.set})
		}
	}
	if p.Mode == "gfw" {
		steps, err := p.librarySteps(RoutingLibraryRef{ID: p.GFWLibraryID, Target: "proxy"}, "gfw")
		if err != nil {
			return nil, err
		}
		plan.steps = append(plan.steps, steps...)
	}
	if p.Mode == "smart" {
		plan.steps = append(plan.steps, ruleStep{source: "cn", target: "DIRECT", matches: domesticMatches})
		if !p.InlineOnly {
			plan.steps = append(plan.steps, countrySteps("DIRECT", p.ResolveCN || p.parallelEnabled())...)
		}
	}
	return plan, nil
}

// RoutingPreview describes a match in the generated, inline rules. A fallback
// can be superseded by clients' downloaded lists or geolocation databases.
type RoutingPreview struct {
	Source      string `json:"source"`
	Kind        string `json:"kind,omitempty"`
	Value       string `json:"value,omitempty"`
	Target      string `json:"target"`
	Preferred   string `json:"preferred,omitempty"`
	Library     string `json:"library,omitempty"`
	DNS         string `json:"dns,omitempty"`
	Conditional bool   `json:"conditional,omitempty"`
}

// Preview never resolves a destination or contacts a rule provider.
func (p *SubscriptionRouting) Preview(destination string) (RoutingPreview, error) {
	host := strings.ToLower(strings.TrimSpace(destination))
	ip, err := netip.ParseAddr(host)
	if err != nil {
		host = strings.TrimSuffix(host, ".")
		if !validBuilderDomain(host) || strings.Trim(host, "0123456789.") == "" {
			return RoutingPreview{}, fmt.Errorf("请输入单个域名或 IP，不含协议、路径和端口")
		}
	} else if ip.Zone() != "" {
		return RoutingPreview{}, fmt.Errorf("请填写不含区域标识的 IP")
	}
	ip = ip.Unmap()
	plan, err := p.compile()
	if err != nil {
		return RoutingPreview{}, err
	}
	result := RoutingPreview{Source: "final", Target: plan.final}
matches:
	for _, step := range plan.steps {
		for _, m := range step.matches {
			if m.matches(host, ip) {
				result.Source, result.Target = step.source, step.target
				result.Library = step.library
				result.Conditional = false // the preview identified a concrete inline match
				result.Kind, result.Value = m.kind, m.value
				break matches
			}
		}
		if step.source == "lan" {
			continue
		}
		if ip.IsValid() && len(step.set.ips) > 0 || !ip.IsValid() && len(step.set.sites) > 0 {
			result.Conditional = true
		}
	}
	for _, s := range plan.selectors {
		if s.name == result.Target {
			result.Preferred = s.preferred
		}
	}
	if !ip.IsValid() {
		result.DNS = p.dnsFor(result.Source, result.Target)
		if result.Source == "final" && p.parallelEnabled() {
			result.DNS = "parallel"
		}
	}
	return result, nil
}
