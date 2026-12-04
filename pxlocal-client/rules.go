package main

import (
	"fmt"
	"net/netip"
	"strings"
)

const recommendedRules = `*.github.com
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

type RuleText struct {
	Proxy    string `json:"proxy_text"`
	Direct   string `json:"direct_text"`
	Fallback string `json:"fallback,omitempty"`
}

type ruleset struct {
	exact    map[string]bool
	suffix   map[string]bool
	networks []netip.Prefix
}

type rules struct {
	proxy, direct ruleset
	defaultProxy  bool
}

func compileRules(source RuleText) (rules, error) {
	newSet := func() ruleset { return ruleset{exact: make(map[string]bool), suffix: make(map[string]bool)} }
	result := rules{proxy: newSet(), direct: newSet()}
	switch source.Fallback {
	case "", "direct":
	case "proxy":
		result.defaultProxy = true
	default:
		return rules{}, fmt.Errorf("未命中规则时的策略无效（使用 direct 或 proxy）")
	}
	for _, input := range []struct {
		text   string
		direct bool
	}{{source.Proxy, false}, {source.Direct, true}} {
		for i, line := range strings.Split(input.text, "\n") {
			line = strings.TrimSpace(strings.TrimPrefix(line, "\ufeff"))
			if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") || strings.HasPrefix(line, "!") || strings.HasPrefix(line, "[") {
				continue
			}
			words := strings.Fields(strings.SplitN(line, "#", 2)[0])
			if strings.EqualFold(strings.Join(words, ""), "@withresult") || len(words) == 2 && words[0] == "*" && strings.EqualFold(words[1], "+direct") {
				continue
			}
			set := &result.proxy
			if input.direct {
				set = &result.direct
			}
			if len(words) == 2 {
				switch strings.ToLower(words[1]) {
				case "+direct":
					set = &result.direct
				case "+proxy":
					// A rule pasted into the explicit direct list stays direct
					// unless it carries an explicit SwitchyOmega action.
					set = &result.proxy
				default:
					return rules{}, fmt.Errorf("规则第 %d 行的动作无效（使用 +proxy 或 +direct）", i+1)
				}
			} else if len(words) != 1 {
				return rules{}, fmt.Errorf("规则第 %d 行格式错误", i+1)
			}
			host := canonicalHost(words[0])
			if prefix, err := netip.ParsePrefix(host); err == nil {
				set.networks = append(set.networks, prefix.Masked())
			} else if addr, err := netip.ParseAddr(host); err == nil {
				set.exact[addr.Unmap().String()] = true
			} else if suffix, ok := strings.CutPrefix(host, "*."); ok && validHost(suffix) {
				set.suffix[suffix] = true
			} else if validHost(host) {
				set.exact[host] = true
			} else {
				return rules{}, fmt.Errorf("规则第 %d 行不是有效域名、IP 或 CIDR", i+1)
			}
		}
	}
	return result, nil
}

func (r ruleset) matches(host string, addresses []netip.Addr) bool {
	if r.exact[host] {
		return true
	}
	if _, err := netip.ParseAddr(host); err != nil {
		for name := host; ; {
			if r.suffix[name] {
				return true
			}
			_, rest, ok := strings.Cut(name, ".")
			if !ok {
				break
			}
			name = rest
		}
	}
	for _, address := range addresses {
		if r.exact[address.Unmap().String()] {
			return true
		}
		for _, prefix := range r.networks {
			if prefix.Contains(address) || prefix.Contains(address.Unmap()) {
				return true
			}
		}
	}
	return false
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

func (r rules) decision(mode, host string, addresses []netip.Addr) (proxy bool, private netip.Addr) {
	for _, address := range addresses {
		if privateAddress(address) {
			return false, address
		}
	}
	if host == "localhost" || strings.HasSuffix(host, ".localhost") || host == "local" || strings.HasSuffix(host, ".local") {
		return false, netip.Addr{}
	}
	switch mode {
	case "global":
		return true, netip.Addr{}
	case "rule":
		if r.direct.matches(host, addresses) {
			return false, netip.Addr{}
		}
		return r.proxy.matches(host, addresses) || r.defaultProxy, netip.Addr{}
	default:
		return false, netip.Addr{}
	}
}
