package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net/url"
	"reflect"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

// The UI never needs a node, provider, URL or credential from the file.
type offlinePreview struct {
	RemoteNodes     bool   `json:"remote_nodes,omitempty"`
	Name            string `json:"name"`
	Kind            string `json:"kind"`
	Engine          string `json:"engine"`
	Nodes           int    `json:"nodes"`
	Groups          int    `json:"groups"`
	Rules           int    `json:"rules"`
	Remote          int    `json:"remote"`
	Skipped         int    `json:"skipped"`
	Insecure        int    `json:"insecure"`
	PreviousNodes   int    `json:"previous_nodes"`
	PreviousPartial bool   `json:"previous_partial"`
	ReplaceHidden   int    `json:"replace_hidden,omitempty"`
	ReplaceBlocked  string `json:"replace_blocked,omitempty"`
	Running         bool   `json:"running"`
	Active          bool   `json:"active"`
	Duplicate       bool   `json:"duplicate"`
	CopyName        string `json:"copy_name,omitempty"`
	CanReplace      bool   `json:"can_replace"`
	CanActivate     bool   `json:"can_activate"`
	ActivateDefault bool   `json:"activate_default"`
	Review          string `json:"review"`
}

type offlineDraft struct {
	feed     Feed
	bodies   feedBodies
	profiles []Profile
	config   map[string]any
	names    map[string]bool
	xray     []xrayNode
	state    string
}

type offlineApproval struct {
	state             string
	replace, activate bool
}

var offlineChanged = errors.New("配置或运行状态已变化，请重新预览")
var privateOfflineName = regexp.MustCompile("(?i)://|[?@/\\\\]|(?:token|password|secret|passwd|sig(?:nature)?|api[-_]?key|access[-_]?key)\\s*[:=]|[a-z0-9_-]{32,}")

func offlineName(raw string) string {
	value := strings.TrimSpace(raw)
	if utf8.RuneCountInString(value) > 120 || privateOfflineName.MatchString(value) ||
		strings.ContainsFunc(value, func(r rune) bool { return unicode.IsControl(r) || unicode.In(r, unicode.Bidi_Control) }) {
		return ""
	}
	return value
}

func offlineID(kind, name string) string {
	switch kind {
	case "flyx":
		return feedID("json:", name)
	case "mihomo":
		return feedID("yaml:", name)
	}
	return feedID(kind+":", name)
}

// Never cache a signed subscription URL pasted alongside actual nodes. Plain
// HTTP proxy links are still counted as unsupported by this Xray importer.
func containsSubscriptionAddress(line string) bool {
	scheme, _, ok := strings.Cut(line, "://")
	if !ok || !strings.EqualFold(scheme, "http") && !strings.EqualFold(scheme, "https") {
		return false
	}
	u, err := url.Parse(line)
	if err != nil || u.Path != "" && u.Path != "/" {
		return true
	}
	for key := range u.Query() {
		switch strings.ToLower(key) {
		case "token", "access_token", "access-token", "signature", "sig", "key", "api_key", "api-key", "apikey", "x-amz-signature":
			return true
		}
	}
	return false
}

func (a *app) offlineState() string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return backupState(a.revision, a.run != nil)
}

func (a *app) reviewOffline(kind string, input actionInput) (offlineDraft, offlinePreview, error) {
	var d offlineDraft
	var p offlinePreview
	if len(input.Texts) != 1 || strings.TrimSpace(input.Texts[0]) == "" {
		return d, p, errors.New("请选择文件或粘贴一份订阅配置")
	}
	raw := input.Texts[0]
	if len(raw) > maxYAML || kind == "flyx" && len(raw) > maxJSON {
		return d, p, errors.New("订阅文件过大")
	}
	if p.Name = offlineName(input.Name); p.Name == "" && strings.TrimSpace(input.Name) != "" {
		return d, p, errors.New("请使用简短的配置名称，避免包含链接、密钥或路径")
	}
	p.Kind = kind
	p.Engine = kind
	body := []byte(raw)
	switch kind {
	case "flyx":
		sub, err := parseSubscription(bytes.NewReader(body))
		if err != nil {
			return d, p, err
		}
		if len(sub.Nodes) == 0 {
			return d, p, errors.New("订阅中没有可导入的 HTTPS 节点")
		}
		p.Engine = "https"
		p.Name = firstName(p.Name, firstName(offlineName(sub.Name), "FLYX"))
		d.feed.Meta = sub.Meta
		d.profiles = sub.Nodes
	case "mihomo", "singbox":
		parse := readMihomoYAML
		if kind == "singbox" {
			parse, d.bodies.singbox = readSingboxJSON, body
		} else {
			d.bodies.yaml = body
		}
		config, err := parse(body)
		if err != nil {
			return d, p, err
		}
		d.names = p.countConfig(config)
		d.config = config
	case "xray":
		text, err := shareLinkText(body)
		if err != nil {
			return d, p, fmt.Errorf("Xray 订阅内容无效：%w", err)
		}
		for line := range strings.SplitSeq(text, "\n") {
			line = strings.TrimSpace(line)
			if containsSubscriptionAddress(line) {
				return d, p, errors.New("内容中含有订阅地址，请使用「拉取订阅」或移除地址后重新预览")
			}
			if line != "" && !strings.HasPrefix(line, "#") {
				p.Skipped++
			}
		}
		nodes, err := parseXrayList(text, "")
		if err != nil {
			return d, p, fmt.Errorf("Xray 订阅内容无效：%w", err)
		}
		p.Nodes = len(nodes)
		d.xray = nodes
		p.Skipped -= len(nodes)
		d.bodies.base64 = body
	default:
		return d, p, errors.New("无效的导入格式")
	}
	p.Name = firstName(p.Name, "离线 "+engineName(kind)+" 配置")
	d.feed.Name, d.feed.Kind, d.feed.ID = p.Name, kind, offlineID(kind, p.Name)
	a.mu.Lock()
	cfg, revision := a.cfg, a.revision
	p.Running = a.run != nil
	a.mu.Unlock()
	d.state = backupState(revision, p.Running)
	version := feedID("profile:", raw)
	p.Review = feedID("import:"+d.state+":"+d.feed.ID+":", version)
	if err := a.checkOfflineMatch(cfg, &d, &p, version); err != nil {
		return d, p, err
	}
	p.CanActivate = p.Engine == cfg.Engine && (p.Nodes > 0 || p.RemoteNodes)
	p.ActivateDefault = p.CanActivate && !p.Running && len(cfg.Feeds) == 0 && len(cfg.Profiles) == 0
	return d, p, nil
}

func (p *offlinePreview) countConfig(config map[string]any) map[string]bool {
	list := func(v any) []any { items, _ := v.([]any); return items }
	names := map[string]bool{}
	entries := func(items any, key string) {
		for _, raw := range list(items) {
			item, _ := raw.(map[string]any)
			name, kind := stringField(item, key), stringField(item, "type")
			if subscriptionPolicyGroup(mihomoProxy{Type: kind}) {
				p.Groups++
				continue
			}
			if clashDirect(kind) || clashReject(kind) || strings.EqualFold(kind, "dns") || protectedProxyName(name) {
				continue
			}
			if name == "" || names[name] {
				p.Skipped++
				continue
			}
			names[name] = true
			tls, _ := item["tls"].(map[string]any)
			if item["skip-cert-verify"] == true || tls["insecure"] == true {
				p.Insecure++
			}
		}
	}
	if p.Kind == "mihomo" {
		p.Groups = len(list(config["proxy-groups"]))
		p.Rules = len(list(config["rules"]))
		entries(config["proxies"], "name")
		for _, key := range []string{"proxy-providers", "rule-providers"} {
			providers, _ := config[key].(map[string]any)
			for _, value := range providers {
				source, _ := value.(map[string]any)
				if key == "proxy-providers" {
					entries(source["payload"], "name")
				}
				if source["type"] == "http" {
					p.Remote++
					p.RemoteNodes = p.RemoteNodes || key == "proxy-providers"
				}
			}
		}
	} else {
		entries(config["outbounds"], "tag")
		entries(config["endpoints"], "tag")
		route, _ := config["route"].(map[string]any)
		p.Rules = len(list(route["rules"]))
		for _, value := range list(route["rule_set"]) {
			set, _ := value.(map[string]any)
			if set["type"] == "remote" {
				p.Remote++
			}
		}
	}
	p.Nodes = len(names)
	return names
}

// Count the same FLYX endpoints that replaceHTTPSNodes would keep. A local
// fixed IP and source-specific identity are not part of the imported data.
func (a *app) checkOfflineMatch(cfg Config, d *offlineDraft, p *offlinePreview, version string) error {
	var next []Profile
	var prior map[string][]Profile
	if d.profiles != nil {
		temp := Config{SourceStates: make(map[string]sourceState)}
		temp.replaceHTTPSNodes(d.feed.ID, d.profiles)
		next = temp.Profiles
		p.Nodes, p.Skipped = len(next), len(d.profiles)-len(next)
		for _, node := range next {
			if node.Insecure {
				p.Insecure++
			}
		}
		prior = make(map[string][]Profile)
		for _, node := range cfg.Profiles {
			if node.Feed != "" {
				prior[node.Feed] = append(prior[node.Feed], node)
			}
		}
	}
	used := make(map[string]bool, len(cfg.Feeds))
	for _, f := range cfg.Feeds {
		used[f.Name] = true
		if f.URL != "" || f.Kind != p.Kind {
			continue
		}
		if d.profiles != nil {
			if slices.EqualFunc(prior[f.ID], next, func(x, y Profile) bool {
				x.ID, x.Feed, x.IP = y.ID, y.Feed, y.IP
				return x == y
			}) && reflect.DeepEqual(f.Meta, d.feed.Meta) {
				p.Duplicate = true
			}
			continue
		}
		saved, ext, content := f.YAML, ".yaml", d.bodies.yaml
		switch p.Kind {
		case "singbox":
			saved, ext, content = f.Singbox, ".json", d.bodies.singbox
		case "xray":
			saved, ext, content = f.Base64, ".txt", d.bodies.base64
		}
		if saved == version && safeProfileID(f.ID) {
			old, err := readProfileFile(a.cachePath(f.ID, saved, ext))
			p.Duplicate = p.Duplicate || err == nil && bytes.Equal(old, content)
		}
	}
	old, exists := cfg.feed(d.feed.ID)
	if exists && (old.Kind != p.Kind || old.URL != "") {
		return errors.New("名称与其他订阅冲突，请修改配置名称")
	}
	if exists {
		p.Active = cfg.sourceID() == old.ID
		p.reviewFilters(d, old.ExcludeKeywords, next)
		p.CanReplace = p.ReplaceBlocked == ""
		switch p.Kind {
		case "flyx":
			p.PreviousNodes = len(prior[old.ID])
		case "xray":
			old.ExcludeKeywords = nil
			p.PreviousNodes = len(a.readXrayNodes(old))
			p.PreviousPartial = p.PreviousNodes == 0
		default:
			index := a.storedFeedNodes(cfg, old, nil)
			p.PreviousNodes, p.PreviousPartial = len(index.names), index.partial
		}
	}
	if exists || used[p.Name] {
		for suffix := 2; ; suffix++ {
			name := fmt.Sprintf("%s %d", p.Name, suffix)
			if !used[name] {
				p.CopyName = name
				break
			}
		}
	}
	return nil
}

// The incoming decoded map is isolated from both the active configuration and
// the original bytes. Use the normal filter so relay dependencies count too.
func (p *offlinePreview) reviewFilters(d *offlineDraft, patterns []string, next []Profile) {
	if len(patterns) != 0 {
		switch p.Kind {
		case "mihomo", "singbox":
			filter := filterMihomoNodes
			if p.Kind == "singbox" {
				filter = filterSingboxNodes
			}
			excluded, err := filter(d.config, patterns)
			if err != nil {
				p.ReplaceBlocked = "现有排除规则会移除必要的中转节点，只能另存为副本。"
				return
			}
			for name := range excluded {
				if d.names[name] {
					p.ReplaceHidden++
				}
			}
		default:
			filter := compileExcludeKeywords(patterns)
			for _, node := range next {
				if filter.matches(node.Name) {
					p.ReplaceHidden++
				}
			}
			for _, node := range d.xray {
				if filter.matches(node.Name) {
					p.ReplaceHidden++
				}
			}
		}
	}
	if !p.RemoteNodes && p.Nodes > 0 && p.ReplaceHidden >= p.Nodes {
		p.ReplaceBlocked = "现有排除规则会隐藏全部节点，只能另存为副本。"
	} else if p.Active && !p.RemoteNodes && p.Nodes == 0 {
		p.ReplaceBlocked = "未识别到可用节点，无法替换当前来源。"
	}
}

func (a *app) importOffline(ctx context.Context, kind string, input actionInput) error {
	d, preview, err := a.reviewOffline(kind, input)
	if err != nil {
		return err
	}
	// Internal callers can still use the original update-by-name operation.
	// The control page requires an explicit review for every offline format.
	if input.Review != "" {
		if preview.Review != input.Review {
			return offlineChanged
		}
		if preview.Duplicate {
			return errors.New("已有相同内容的离线订阅，无需重复导入")
		}
		replace := input.Mode == "replace"
		switch {
		case replace && preview.CanReplace:
		case input.Mode == "copy" && preview.CopyName != "":
			d.feed.Name = preview.CopyName
			d.feed.ID = offlineID(kind, preview.CopyName)
		case input.Mode == "create" && preview.CopyName == "":
		default:
			return offlineChanged
		}
		if input.Activate && !preview.CanActivate {
			return errors.New("请先选择与此配置匹配的内核")
		}
		d.bodies.offline = &offlineApproval{state: d.state, replace: replace, activate: input.Activate}
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	d.feed.AttemptedAt, d.feed.SyncedAt = time.Now(), time.Now()
	return a.saveFeed(d.feed, d.bodies, d.profiles, d.profiles != nil, false)
}
