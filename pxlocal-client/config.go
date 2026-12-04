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
	"net/url"
	"os"
	"path/filepath"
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
	SystemProxy bool `json:"system_proxy"`
	EnvVars     bool `json:"env_vars"`
	AutoStart   bool `json:"auto_start"`
}

type Feed struct {
	ID          string            `json:"id"`
	Name        string            `json:"name"`
	URL         string            `json:"url,omitempty"`
	Kind        string            `json:"kind,omitempty"`
	YAML        string            `json:"yaml,omitempty"`
	Meta        *subscriptionMeta `json:"subscription,omitempty"`
	AutoSync    bool              `json:"auto_sync"`
	SyncedAt    time.Time         `json:"synced_at"`
	AttemptedAt time.Time         `json:"attempted_at"`
	SyncError   string            `json:"sync_error,omitempty"`
}

type Config struct {
	Version    int       `json:"version"`
	Engine     string    `json:"engine"`
	MihomoFeed string    `json:"mihomo_feed,omitempty"`
	Mode       string    `json:"mode"`
	Theme      string    `json:"theme,omitempty"`
	HTTPPort   int       `json:"http_port"`
	SOCKSPort  int       `json:"socks_port"`
	Active     string    `json:"active"`
	Profiles   []Profile `json:"profiles"`
	Feeds      []Feed    `json:"feeds"`
	Rules      RuleText  `json:"rules"`
	Settings   Settings  `json:"settings"`
}

func defaults() Config {
	return Config{Version: configVersion, Engine: "https", Mode: "rule", HTTPPort: 7890, SOCKSPort: 7891,
		Profiles: []Profile{}, Feeds: []Feed{}, Rules: RuleText{Proxy: recommendedRules}}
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
	if _, ok := c.profile(c.Active); ok {
		return
	}
	c.Active = ""
	if len(c.Profiles) > 0 {
		c.Active = c.Profiles[0].ID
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

func (c Config) mihomoProfile() Feed {
	f, _ := c.feed(c.MihomoFeed)
	return f
}

func (c *Config) validate() (rules, error) {
	if c.Version != configVersion || !validMode(c.Mode) {
		return rules{}, errors.New("配置版本或分流模式无效")
	}
	if c.Engine == "" {
		c.Engine = "https"
	}
	if c.Engine != "https" && c.Engine != "mihomo" {
		return rules{}, errors.New("无效的代理内核")
	}
	if c.mihomoProfile().YAML == "" {
		c.MihomoFeed = ""
		for _, feed := range c.Feeds {
			if feed.YAML != "" {
				c.MihomoFeed = feed.ID
				break
			}
		}
	}
	if !validPort(c.HTTPPort) || !validPort(c.SOCKSPort) || c.HTTPPort == c.SOCKSPort {
		return rules{}, errors.New("请填写两个不同的有效监听端口")
	}
	names := make(map[string]bool)
	for i := range c.Profiles {
		p := &c.Profiles[i]
		if p.ID == "" || names[p.ID] {
			return rules{}, errors.New("配置 ID 缺失或重复")
		}
		names[p.ID] = true
		if err := p.normalize(); err != nil {
			return rules{}, err
		}
	}
	c.selectAvailable()
	return compileRules(c.Rules)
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
		return c, writeJSON(path, c)
	}
	if err != nil {
		return Config{}, err
	}
	defer f.Close()
	err = readJSON(f, &c)
	return c, err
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

type legacyPort int

func (p *legacyPort) UnmarshalJSON(data []byte) error {
	trimmed := strings.TrimSpace(string(data))
	if trimmed == "" || trimmed == "null" {
		return nil
	}
	if strings.HasPrefix(trimmed, `"`) {
		var s string
		if err := json.Unmarshal(data, &s); err != nil {
			return err
		}
		s = strings.TrimSpace(s)
		if s == "" {
			return nil
		}
		n, err := strconv.Atoi(s)
		if err != nil {
			return err
		}
		*p = legacyPort(n)
		return nil
	}
	var n int
	if err := json.Unmarshal(data, &n); err != nil {
		return err
	}
	*p = legacyPort(n)
	return nil
}

func parseLegacyHostPort(raw string) (string, int, error) {
	trimmed := strings.TrimSpace(raw)
	if strings.Contains(trimmed, "://") {
		u, err := url.Parse(trimmed)
		if err != nil || u.Hostname() == "" || u.Port() == "" {
			return "", 0, errors.New("旧版上游地址格式无效")
		}
		n, err := strconv.Atoi(u.Port())
		if err != nil {
			return "", 0, errors.New("旧版上游端口格式无效")
		}
		return u.Hostname(), n, nil
	}
	host, portStr, err := net.SplitHostPort(trimmed)
	if err != nil {
		return "", 0, errors.New("旧版上游地址格式无效")
	}
	n, err := strconv.Atoi(portStr)
	if err != nil {
		return "", 0, errors.New("旧版上游端口格式无效")
	}
	return host, n, nil
}

// Migrate each legacy file independently so users can import them in any order.
func (c *Config) migrateLegacy(text string) error {
	var legacy struct {
		Upstream string     `json:"upstream"`
		Host     string     `json:"upstream_host"`
		Port     legacyPort `json:"upstream_port"`
		Listen   string     `json:"listen"`
		Socks    string     `json:"socks"`
		IP       string     `json:"upstream_ip"`
		SNI      string     `json:"sni"`
		Name     string     `json:"name"`
		Username string     `json:"username"`
		Password string     `json:"password"`
		Insecure bool       `json:"insecure_skip_verify"`
		Proxy    *string    `json:"proxy_text"`
		Direct   *string    `json:"direct_text"`
		Mode     *string    `json:"mode"`
		System   *bool      `json:"system_proxy"`
		Env      *bool      `json:"env_vars"`
	}
	if err := readJSON(strings.NewReader(text), &legacy); err != nil {
		return errors.New("旧版 JSON 格式错误")
	}
	matched := false
	host, port := strings.TrimSpace(legacy.Host), int(legacy.Port)
	if host == "" && strings.TrimSpace(legacy.Upstream) != "" {
		var err error
		host, port, err = parseLegacyHostPort(legacy.Upstream)
		if err != nil {
			return err
		}
	}
	if host != "" {
		p := Profile{ID: uniqueID(), Source: "legacy", Name: legacy.Name, Host: host, Port: port,
			IP: legacy.IP, SNI: legacy.SNI, Username: legacy.Username, Password: legacy.Password, Insecure: legacy.Insecure}
		if err := p.normalize(); err != nil {
			return err
		}
		c.Profiles = append(c.Profiles, p)
		c.Active = p.ID
		matched = true
	}
	if strings.TrimSpace(legacy.Listen) != "" {
		if _, p, err := parseLegacyHostPort(legacy.Listen); err == nil && validPort(p) {
			c.HTTPPort = p
			matched = true
		}
	}
	if strings.TrimSpace(legacy.Socks) != "" {
		if _, p, err := parseLegacyHostPort(legacy.Socks); err == nil && validPort(p) {
			c.SOCKSPort = p
			matched = true
		}
	}
	if legacy.Proxy != nil || legacy.Direct != nil {
		if legacy.Proxy != nil {
			c.Rules.Proxy = *legacy.Proxy
		}
		if legacy.Direct != nil {
			c.Rules.Direct = *legacy.Direct
		}
		matched = true
	}
	if legacy.Mode != nil || legacy.System != nil || legacy.Env != nil {
		if legacy.Mode != nil {
			c.Mode = *legacy.Mode
		}
		if legacy.System != nil {
			c.Settings.SystemProxy = *legacy.System
		}
		if legacy.Env != nil {
			c.Settings.EnvVars = *legacy.Env
		}
		matched = true
	}
	if !matched {
		return errors.New("未找到旧版配置、规则或设置字段")
	}
	return nil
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
	old := make(map[string]Profile)
	kept := make([]Profile, 0, len(c.Profiles)+len(nodes))
	for _, p := range c.Profiles {
		if p.Feed == id {
			old[p.ID] = p
		} else {
			kept = append(kept, p)
		}
	}
	seen := make(map[string]bool)
	for _, p := range nodes {
		hash := sha256.Sum256([]byte(fmt.Sprintf("%s\x00%s\x00%d\x00%s\x00%s", id, p.Host, p.Port, p.SNI, p.Username)))
		p.ID = hex.EncodeToString(hash[:16])
		if seen[p.ID] {
			continue
		}
		seen[p.ID] = true
		p.Source, p.Feed = "flyx", id
		p.IP = old[p.ID].IP
		if _, exists := old[p.ID]; !exists {
			var match string
			for id, previous := range old {
				if p.Name == previous.Name && p.Host == previous.Host && p.Port == previous.Port && p.SNI == previous.SNI {
					if match != "" {
						match = ""
						break
					}
					match = id
				}
			}
			p.IP = old[match].IP
			if match != "" && c.Active == match {
				c.Active = p.ID
			}
		}
		kept = append(kept, p)
	}
	c.Profiles = kept
	c.selectAvailable()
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
