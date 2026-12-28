package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const (
	configVersion = 1
	maxJSON       = 2 << 20
)

type Profile struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Host     string `json:"host"`
	Port     int    `json:"port"`
	SNI      string `json:"sni"`
	Username string `json:"username"`
	Password string `json:"password"`
	IP       string `json:"upstream_ip"`
	Insecure bool   `json:"insecure"`
	Source   string `json:"source"`
	Feed     string `json:"feed,omitempty"`
	Protocol string `json:"protocol,omitempty"`
	LineType string `json:"line_type,omitempty"`
}

type Settings struct {
	SystemProxy bool           `json:"system_proxy"`
	TUN         bool           `json:"tun,omitempty"`
	EnvVars     bool           `json:"env_vars"`
	AutoStart   bool           `json:"auto_start"`
	ProxyBypass string         `json:"proxy_bypass,omitempty"`
	Hotkeys     HotkeySettings `json:"hotkeys,omitempty"`
}

const defaultProxyBypass = "localhost;127.*;[::1]"

var proxyBypassPattern = regexp.MustCompile(`^[a-zA-Z0-9.*?_:/\[\]-]+$`)

func normalizeProxyBypass(raw string) (string, error) {
	if len(raw) > 4096 {
		return "", errors.New("系统代理绕过名单不能超过 4096 字节")
	}
	parts := strings.FieldsFunc(strings.ReplaceAll(raw, "\r\n", "\n"), func(r rune) bool {
		return r == '\n' || r == ',' || r == ';'
	})
	seen := make(map[string]bool)
	var entries []string
	for _, part := range parts {
		item := strings.Trim(part, " ")
		if item == "" {
			continue
		}
		key := strings.ToLower(item)
		if key != "<local>" && !proxyBypassPattern.MatchString(item) {
			return "", errors.New("系统代理绕过名单含有无效字符")
		}
		if !seen[key] {
			seen[key] = true
			entries = append(entries, item)
		}
	}
	return strings.Join(entries, ";"), nil
}

func windowsProxyOverride(custom string) string {
	normalized, err := normalizeProxyBypass(custom)
	if err != nil || normalized == "" {
		return defaultProxyBypass
	}
	base := strings.Split(defaultProxyBypass, ";")
	for _, item := range strings.Split(normalized, ";") {
		switch strings.ToLower(item) {
		case "localhost", "127.*", "[::1]":
		default:
			base = append(base, item)
		}
	}
	return strings.Join(base, ";")
}

type Feed struct {
	ID                string               `json:"id"`
	Name              string               `json:"name"`
	URL               string               `json:"url,omitempty"`
	Kind              string               `json:"kind,omitempty"`
	YAML              string               `json:"yaml,omitempty"`
	Singbox           string               `json:"singbox,omitempty"`
	Base64            string               `json:"base64,omitempty"`
	Meta              *subscriptionMeta    `json:"subscription,omitempty"`
	AutoSync          bool                 `json:"auto_sync"`
	SyncedAt          time.Time            `json:"synced_at"`
	AttemptedAt       time.Time            `json:"attempted_at"`
	SyncError         string               `json:"sync_error,omitempty"`
	SyncSummary       string               `json:"sync_summary,omitempty"`
	SyncNodeChanges   *subscriptionChanges `json:"sync_node_changes,omitempty"`
	ExcludeKeywords   []string             `json:"exclude_keywords,omitempty"`
	DisabledFeedRules []string             `json:"disabled_feed_rules,omitempty"`
	// Existing feeds keep desktop DNS until explicitly enabled.
	UseSubscriptionDNS bool `json:"use_subscription_dns,omitempty"`
}

type Config struct {
	Version           int                    `json:"version"`
	Engine            string                 `json:"engine"`
	MihomoFeed        string                 `json:"mihomo_feed,omitempty"`
	SingboxFeed       string                 `json:"singbox_feed,omitempty"`
	XrayGroups        map[string]string      `json:"xray_groups,omitempty"` // Active source selections, with the legacy JSON key retained.
	XrayActive        string                 `json:"xray_active,omitempty"`
	Mode              string                 `json:"mode"`
	DelayTestURL      string                 `json:"delay_test_url,omitempty"`
	AutoFailover      bool                   `json:"auto_failover,omitempty"`
	Theme             string                 `json:"theme,omitempty"`
	Sidebar           string                 `json:"sidebar,omitempty"`
	NodeList          bool                   `json:"node_list,omitempty"`
	HTTPPort          int                    `json:"http_port"`
	SOCKSPort         int                    `json:"socks_port"`
	AllowLAN          bool                   `json:"allow_lan,omitempty"`
	Active            string                 `json:"active"`
	ActiveFeedID      string                 `json:"active_feed_id"`
	SourceStates      map[string]sourceState `json:"source_states"`
	Profiles          []Profile              `json:"profiles"`
	Feeds             []Feed                 `json:"feeds"`
	CustomRules       []CustomRule           `json:"custom_rules"`
	InterruptOnSwitch bool                   `json:"interrupt_on_switch,omitempty"`
	DisabledFeedRules []string               `json:"disabled_feed_rules,omitempty"`
	RuleFallback      string                 `json:"rule_fallback,omitempty"`
	LegacyRules       *RuleText              `json:"rules,omitempty"`
	Settings          Settings               `json:"settings"`
}

func defaults() Config {
	return Config{Version: configVersion, Engine: "https", Mode: "rule", HTTPPort: 7890, SOCKSPort: 7891,
		Profiles: []Profile{}, Feeds: []Feed{}, CustomRules: []CustomRule{}}
}

func localAddress(port int) string {
	return net.JoinHostPort("127.0.0.1", strconv.Itoa(port))
}

func uniqueID() string {
	return hex.EncodeToString(randBytes(16))
}

func randBytes(n int) []byte {
	bytes := make([]byte, n)
	if _, err := rand.Read(bytes); err != nil {
		panic(err)
	}
	return bytes
}

func validPort(port int) bool { return port > 0 && port <= 65535 }

func validMode(mode string) bool {
	return mode == "rule" || mode == "global" || mode == "direct"
}

func (p *Profile) normalize() error {
	if p.Protocol == "" {
		p.Protocol = "https"
	}
	p.Host = canonicalHost(strings.TrimSpace(p.Host))
	p.SNI = canonicalHost(strings.TrimSpace(p.SNI))
	p.IP = strings.TrimSpace(p.IP)
	if !validHost(p.Host) || !validPort(p.Port) || p.SNI != "" && !validHost(p.SNI) {
		return errors.New("请填写有效的上游地址、端口和 SNI")
	}
	if p.IP != "" {
		ip, err := netip.ParseAddr(p.IP)
		if err != nil || ip.Zone() != "" {
			return errors.New("固定 IP 格式无效")
		}
	}
	if strings.Contains(p.Username, ":") || (p.Username == "") != (p.Password == "") {
		return errors.New("用户名不能含冒号，用户名和密码须同时填写或留空")
	}
	p.Name = strings.TrimSpace(p.Name)
	if p.Name == "" {
		p.Name = p.Host
	}
	return nil
}

func (c Config) profile(id string) (Profile, bool) {
	for _, p := range c.Profiles {
		if p.ID == id {
			return p, true
		}
	}
	return Profile{}, false
}

func (c *Config) selectAvailable() {
	feed, _ := c.feed(c.ActiveFeedID)
	excludes := compileExcludeKeywords(feed.ExcludeKeywords)
	if p, ok := c.profile(c.Active); ok && p.Feed == c.ActiveFeedID && !excludes.matches(p.Name) {
		return
	}
	c.Active = ""
	for _, p := range c.Profiles {
		if p.Feed == c.ActiveFeedID && !excludes.matches(p.Name) {
			c.Active = p.ID
			break
		}
	}
}

func (c Config) feed(id string) (Feed, bool) {
	for _, f := range c.Feeds {
		if f.ID == id {
			return f, true
		}
	}
	return Feed{}, false
}

func (c *Config) validate() error {
	if c.Version != configVersion || !validMode(c.Mode) {
		return errors.New("配置版本或分流模式无效")
	}
	if c.Engine == "" {
		c.Engine = "https"
	}
	if engineName(c.Engine) == "" {
		return errors.New("无效的代理内核")
	}
	c.migrateSources("")
	if !validPort(c.HTTPPort) || !validPort(c.SOCKSPort) || c.HTTPPort == c.SOCKSPort {
		return errors.New("请填写两个不同的有效监听端口")
	}
	bypass, err := normalizeProxyBypass(c.Settings.ProxyBypass)
	if err != nil {
		return err
	}
	c.Settings.ProxyBypass = bypass
	if err := c.Settings.Hotkeys.normalize(); err != nil {
		return err
	}
	c.DelayTestURL, err = normalizeDelayURL(c.DelayTestURL)
	if err != nil {
		return err
	}
	for i := range c.Feeds {
		c.Feeds[i].ExcludeKeywords, err = normalizeExcludeKeywords(c.Feeds[i].ExcludeKeywords)
		if err != nil {
			return err
		}
		c.Feeds[i].DisabledFeedRules, err = normalizeDisabledFeedRules(c.Feeds[i].DisabledFeedRules)
		if err != nil {
			return err
		}
	}
	c.DisabledFeedRules, err = normalizeDisabledFeedRules(c.DisabledFeedRules)
	if err != nil {
		return err
	}
	names := make(map[string]bool)
	for i := range c.Profiles {
		p := &c.Profiles[i]
		if p.ID == "" || names[p.ID] {
			return errors.New("配置 ID 缺失或重复")
		}
		names[p.ID] = true
		if err := p.normalize(); err != nil {
			return err
		}
	}
	if !validRuleFallback(c.RuleFallback) {
		return errors.New("未命中规则时的策略无效（使用 auto、direct 或 proxy）")
	}
	if c.RuleFallback == "auto" {
		c.RuleFallback = ""
	}
	if c.CustomRules == nil {
		c.CustomRules = []CustomRule{}
	}
	ruleIDs := make(map[string]bool, len(c.CustomRules))
	for i := range c.CustomRules {
		r := &c.CustomRules[i]
		if r.ID == "" || ruleIDs[r.ID] {
			r.ID = uniqueID()
		}
		ruleIDs[r.ID] = true
		if err := r.normalize(); err != nil {
			return fmt.Errorf("第 %d 条自定义规则无效：%w", i+1, err)
		}
	}
	c.LegacyRules = nil
	if c.ActiveFeedID != "" {
		if _, ok := c.feed(c.ActiveFeedID); !ok {
			c.restoreSource("")
		}
	}
	c.selectAvailable()
	c.rememberSource()
	for _, state := range c.SourceStates {
		if err := validateGroupSelections(state.GroupSelections); err != nil {
			return err
		}
	}
	c.MihomoFeed = c.clashFeed("mihomo").ID
	c.SingboxFeed = c.clashFeed("singbox").ID
	return nil
}

func readJSON(r io.Reader, dest any) error {
	return readJSONLimit(r, dest, maxJSON)
}

func readJSONLimit(r io.Reader, dest any, limit int64) error {
	body, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil {
		return err
	}
	if int64(len(body)) > limit {
		return errors.New("JSON 超过大小限制")
	}
	return json.Unmarshal(stripBOM(body), dest)
}

func stripBOM(body []byte) []byte {
	if len(body) >= 3 && string(body[:3]) == "\xef\xbb\xbf" {
		return body[3:]
	}
	return body
}

func loadConfig(path string) (Config, error) {
	c := defaults()
	f, err := os.Open(path)
	if errors.Is(err, os.ErrNotExist) {
		c.migrateSources("")
		return c, writeJSON(path, c)
	}
	if err != nil {
		return Config{}, err
	}
	defer f.Close()
	c.CustomRules = nil
	if err = readJSON(f, &c); err != nil {
		return c, err
	}
	// Older versions persisted the original sync error, possibly including
	// a signed request. Mask that historical text before exposing the state.
	for i := range c.Feeds {
		c.Feeds[i].SyncError = redactDetail(c.Feeds[i].SyncError)
	}
	if c.CustomRules == nil && c.LegacyRules != nil {
		c.CustomRules, c.RuleFallback = migrateLegacyRuleText(*c.LegacyRules)
		c.LegacyRules = nil
	}
	if c.CustomRules == nil {
		c.CustomRules = []CustomRule{}
	}
	if c.SourceStates == nil {
		a := app{path: path}
		c.migrateSources(a.xrayFeedForNode(c, c.XrayActive))
	} else {
		if _, exists := c.feed(c.ActiveFeedID); c.ActiveFeedID != "" && !exists {
			c.ActiveFeedID = ""
		}
		c.restoreSource(c.ActiveFeedID)
		c.selectAvailable()
		c.rememberSource()
	}
	return c, nil
}

func writeJSON(path string, value any) error {
	data, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return err
	}
	if len(data)+1 > maxJSON {
		return errors.New("配置超过 2 MB")
	}
	return writeFile(path, append(data, '\n'))
}

func writeFile(path string, data []byte) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".pxlocal-*.tmp")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(data)
	if err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil || closeErr != nil {
		return errors.Join(err, closeErr)
	}
	return os.Rename(f.Name(), path)
}

type subscription struct {
	Version int               `json:"version"`
	Name    string            `json:"name"`
	Nodes   []Profile         `json:"nodes"`
	Meta    *subscriptionMeta `json:"subscription,omitempty"`
}

func parseSubscription(reader io.Reader) (subscription, error) {
	var sub subscription
	if err := readJSON(reader, &sub); err != nil || sub.Version != 1 || sub.Nodes == nil {
		return subscription{}, fmt.Errorf("需要版本为 1 的 %s 订阅 JSON", appName)
	}
	for i := range sub.Nodes {
		p := &sub.Nodes[i]
		p.IP = ""
		if err := p.normalize(); err != nil {
			return subscription{}, fmt.Errorf("第 %d 个节点无效：%w", i+1, err)
		}
	}
	return sub, nil
}

func (c *Config) replaceHTTPSNodes(id string, nodes []Profile) {
	state := c.SourceStates[id]
	if id == c.ActiveFeedID {
		state.ActiveNode = c.Active
	}
	old := make(map[string]int)
	kept := make([]Profile, 0, len(c.Profiles)+len(nodes))
	for i, p := range c.Profiles {
		if p.Feed == id {
			old[p.ID] = i
		} else {
			kept = append(kept, p)
		}
	}
	start := len(kept)
	seen := make(map[string]bool, len(nodes))
	exact := 0
	for _, p := range nodes {
		hash := sha256.Sum256([]byte(fmt.Sprintf("%s\x00%s\x00%d\x00%s\x00%s", id, p.Host, p.Port, p.SNI, p.Username)))
		p.ID = hex.EncodeToString(hash[:16])
		if seen[p.ID] {
			continue
		}
		seen[p.ID] = true
		p.Source, p.Feed, p.IP = "flyx", id, ""
		if index, ok := old[p.ID]; ok {
			exact++
			p.IP = c.Profiles[index].IP
		}
		kept = append(kept, p)
	}
	if exact < len(old) && exact < len(kept)-start {
		state.inheritHTTPSNodes(c.Profiles, old, kept[start:], seen)
	}
	c.Profiles = kept
	c.SourceStates[id] = state
	if id == c.ActiveFeedID {
		c.Active = state.ActiveNode
		c.selectAvailable()
	}
}

func (c *Config) storeFeed(feed Feed) {
	for i := range c.Feeds {
		if c.Feeds[i].ID == feed.ID {
			c.Feeds[i] = feed
			return
		}
	}
	c.Feeds = append(c.Feeds, feed)
}
