package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strconv"
	"strings"
	"time"
)

const (
	backupFormat  = "flyxmesh-backup"
	backupVersion = 1
)

type configBackup struct {
	Format          string     `json:"format"`
	Version         int        `json:"version"`
	ExportedAt      time.Time  `json:"exported_at"`
	IncludesSecrets bool       `json:"includes_secrets"`
	Data            backupData `json:"data"`
}

type backupData struct {
	Engine            string            `json:"engine"`
	Mode              string            `json:"mode"`
	DelayTestURL      string            `json:"delay_test_url,omitempty"`
	AutoFailover      bool              `json:"auto_failover,omitempty"`
	InterruptOnSwitch bool              `json:"interrupt_on_switch,omitempty"`
	DisabledFeedRules []string          `json:"disabled_feed_rules,omitempty"`
	Theme             string            `json:"theme"`
	HTTPPort          int               `json:"http_port"`
	SOCKSPort         int               `json:"socks_port"`
	AllowLAN          bool              `json:"allow_lan"`
	CustomRules       []CustomRule      `json:"custom_rules"`
	XrayGroups        map[string]string `json:"xray_groups,omitempty"`
	RuleFallback      string            `json:"rule_fallback"`
	ProxyBypass       string            `json:"proxy_bypass"`
	Hotkeys           HotkeySettings    `json:"hotkeys,omitempty"`
	Profiles          []Profile         `json:"profiles,omitempty"`
	MobileProfiles    []json.RawMessage `json:"ios_profiles,omitempty"`
	Feeds             []backupFeed      `json:"feeds,omitempty"`
}

type backupFeed struct {
	ID                string   `json:"id,omitempty"`
	Name              string   `json:"name"`
	URL               string   `json:"url,omitempty"`
	Kind              string   `json:"kind"`
	AutoSync          bool     `json:"auto_sync"`
	ExcludeKeywords   []string `json:"exclude_keywords,omitempty"`
	DisabledFeedRules []string `json:"disabled_feed_rules,omitempty"`
	// Existing feeds keep desktop DNS until explicitly enabled.
	UseSubscriptionDNS bool `json:"use_subscription_dns,omitempty"`
}

type backupRestore struct {
	CustomRules         int  `json:"custom_rules"`
	Profiles            int  `json:"profiles"`
	SkippedProfiles     int  `json:"skipped_profiles"`
	SkippedOfflineFeeds int  `json:"skipped_offline_feeds"`
	FeedsAdded          int  `json:"feeds_added"`
	FeedsExisting       int  `json:"feeds_existing"`
	PortsKeptRunning    bool `json:"ports_kept_running"`
}

func (a *app) exportBackup(includeSecrets bool) configBackup {
	cfg, _ := a.routing()
	data := backupData{
		Engine: cfg.Engine, Mode: cfg.Mode, Theme: cfg.Theme,
		DelayTestURL: cfg.DelayTestURL, AutoFailover: cfg.AutoFailover, Hotkeys: cfg.Settings.Hotkeys,
		InterruptOnSwitch: cfg.InterruptOnSwitch, DisabledFeedRules: cfg.DisabledFeedRules,
		HTTPPort: cfg.HTTPPort, SOCKSPort: cfg.SOCKSPort, AllowLAN: cfg.AllowLAN,
		XrayGroups: maps.Clone(cfg.XrayGroups), CustomRules: cfg.CustomRules, RuleFallback: cfg.RuleFallback, ProxyBypass: cfg.Settings.ProxyBypass,
	}
	// Custom probe URLs can carry signed query parameters. Removing just
	// the parameters could turn the saved address into a different endpoint.
	if !includeSecrets && strings.ContainsAny(data.DelayTestURL, "?#") {
		data.DelayTestURL = ""
	}
	if includeSecrets {
		for _, p := range cfg.Profiles {
			if p.Feed == "" {
				data.Profiles = append(data.Profiles, p)
			}
		}
		for _, f := range cfg.Feeds {
			if f.URL != "" {
				data.Feeds = append(data.Feeds, backupFeed{Name: f.Name, URL: f.URL, Kind: f.Kind, AutoSync: f.AutoSync,
					ExcludeKeywords: f.ExcludeKeywords, DisabledFeedRules: f.DisabledFeedRules, UseSubscriptionDNS: f.UseSubscriptionDNS})
			} else if (len(f.ExcludeKeywords) != 0 || len(f.DisabledFeedRules) != 0 || f.UseSubscriptionDNS) && safeProfileID(f.ID) {
				data.Feeds = append(data.Feeds, backupFeed{ID: f.ID, Name: f.Name, Kind: f.Kind,
					ExcludeKeywords: f.ExcludeKeywords, DisabledFeedRules: f.DisabledFeedRules, UseSubscriptionDNS: f.UseSubscriptionDNS})
			}
		}
	}
	return configBackup{
		Format: backupFormat, Version: backupVersion, ExportedAt: time.Now().UTC(),
		IncludesSecrets: includeSecrets, Data: data,
	}
}

func (f *backupFeed) normalize() error {
	if f.URL == "" && safeProfileID(f.ID) && (len(f.ExcludeKeywords) != 0 || len(f.DisabledFeedRules) != 0 || f.UseSubscriptionDNS) {
		var err error
		f.ExcludeKeywords, err = normalizeExcludeKeywords(f.ExcludeKeywords)
		return err
	}
	u, err := subscriptionURL(f.URL)
	if err != nil || strings.HasSuffix(u.Host, ":") {
		return errors.New("请填写有效的 HTTP(S) 订阅链接")
	}
	if port := u.Port(); port != "" {
		value, err := strconv.Atoi(port)
		if err != nil || !validPort(value) {
			return errors.New("订阅链接端口无效")
		}
	}
	switch f.Kind {
	case "", "auto":
		f.Kind = "mihomo"
		if isFLYXURL(u) {
			f.Kind = "flyx"
		}
	case "flyx", "mihomo":
	default:
		return errors.New("订阅链接类型无效")
	}
	u.Host = strings.ToLower(u.Host)
	f.URL = u.String()
	if f.Kind == "flyx" {
		f.URL = flyxURL(u, "pxlocal")
	}
	f.Name = firstName(f.Name, u.Hostname())
	f.ExcludeKeywords, err = normalizeExcludeKeywords(f.ExcludeKeywords)
	return err
}

func (b configBackup) validate() (backupData, error) {
	var invalid backupData
	if b.Format != backupFormat || b.Version != backupVersion {
		return invalid, errors.New("备份格式或版本不受支持")
	}
	d := b.Data
	if engineName(d.Engine) == "" || !validMode(d.Mode) || (d.Theme != "" && d.Theme != "light" && d.Theme != "dark") {
		return invalid, errors.New("备份中的内核、分流模式或界面主题无效")
	}
	if !validPort(d.HTTPPort) || !validPort(d.SOCKSPort) || d.HTTPPort == d.SOCKSPort {
		return invalid, errors.New("备份须包含两个不同的有效监听端口")
	}
	if !validRuleFallback(d.RuleFallback) {
		return invalid, errors.New("备份中的规则兜底策略无效")
	}
	if err := validateGroupSelections(d.XrayGroups); err != nil {
		return invalid, err
	}
	d.XrayGroups = maps.Clone(d.XrayGroups)
	bypass, err := normalizeProxyBypass(d.ProxyBypass)
	if err != nil {
		return invalid, err
	}
	d.ProxyBypass = bypass
	if err := d.Hotkeys.normalize(); err != nil {
		return invalid, err
	}
	d.DelayTestURL, err = normalizeDelayURL(d.DelayTestURL)
	if err != nil {
		return invalid, err
	}
	d.CustomRules = slices.Clone(d.CustomRules)
	for i := range d.CustomRules {
		if err := d.CustomRules[i].normalize(); err != nil {
			return invalid, fmt.Errorf("备份中第 %d 条自定义规则无效", i+1)
		}
	}
	if !b.IncludesSecrets && (len(d.Profiles) > 0 || len(d.MobileProfiles) > 0 || len(d.Feeds) > 0) {
		return invalid, errors.New("脱敏备份中含有订阅或手动节点")
	}
	d.Profiles = slices.Clone(d.Profiles)
	seen := make(map[string]bool, len(d.Profiles))
	for i := range d.Profiles {
		p := &d.Profiles[i]
		if p.ID == "" || seen[p.ID] || p.Feed != "" || (p.Protocol != "" && p.Protocol != "https") || p.normalize() != nil {
			return invalid, fmt.Errorf("备份中第 %d 个手动节点无效", i+1)
		}
		p.Source = "manual"
		seen[p.ID] = true
	}
	d.Feeds = slices.Clone(d.Feeds)
	for i := range d.Feeds {
		if err := d.Feeds[i].normalize(); err != nil {
			return invalid, fmt.Errorf("备份中第 %d 条订阅无效，请核对链接、类型和过滤条件", i+1)
		}
	}
	return d, nil
}

func (d backupData) edit(running bool, result *backupRestore) func(*Config) error {
	return func(c *Config) error {
		*result = backupRestore{CustomRules: len(d.CustomRules), Profiles: len(d.Profiles), SkippedProfiles: len(d.MobileProfiles)}
		if !supportsTUN(c.Engine) && supportsTUN(d.Engine) {
			// A previously dormant setting must not enable TUN during restore.
			c.Settings.TUN = false
		}
		c.Engine, c.Mode, c.Theme, c.AllowLAN = d.Engine, d.Mode, d.Theme, d.AllowLAN
		c.DelayTestURL, c.AutoFailover = d.DelayTestURL, d.AutoFailover
		c.InterruptOnSwitch, c.DisabledFeedRules = d.InterruptOnSwitch, d.DisabledFeedRules
		c.XrayGroups = d.XrayGroups
		c.Settings.Hotkeys = d.Hotkeys
		if running {
			result.PortsKeptRunning = c.HTTPPort != d.HTTPPort || c.SOCKSPort != d.SOCKSPort
		} else {
			c.HTTPPort, c.SOCKSPort = d.HTTPPort, d.SOCKSPort
		}
		c.CustomRules, c.RuleFallback, c.Settings.ProxyBypass = d.CustomRules, d.RuleFallback, d.ProxyBypass

		nodes := make(map[string]int, len(c.Profiles))
		for i, p := range c.Profiles {
			nodes[p.ID] = i
		}
		for _, p := range d.Profiles {
			if i, found := nodes[p.ID]; found {
				if c.Profiles[i].Feed != "" {
					return errors.New("备份中的手动节点 ID 与现有订阅节点冲突")
				}
				c.Profiles[i] = p
			} else {
				c.Profiles = append(c.Profiles, p)
			}
		}

		indices := make(map[string]int, len(c.Feeds))
		for i, f := range c.Feeds {
			key := backupFeed{URL: f.URL, Kind: f.Kind}
			if err := key.normalize(); err == nil {
				if _, found := indices[key.URL]; !found {
					indices[key.URL] = i
				}
			}
		}
		seen := make(map[string]bool, len(d.Feeds))
		for _, entry := range d.Feeds {
			if entry.URL == "" {
				matched := false
				for i, feed := range c.Feeds {
					if feed.ID == entry.ID && feed.URL == "" {
						matched = true
						c.Feeds[i].ExcludeKeywords = entry.ExcludeKeywords
						c.Feeds[i].DisabledFeedRules = entry.DisabledFeedRules
						c.Feeds[i].UseSubscriptionDNS = entry.UseSubscriptionDNS
						if !seen[entry.ID] {
							result.FeedsExisting++
						}
						break
					}
				}
				if !matched && !seen[entry.ID] {
					result.SkippedOfflineFeeds++
				}
				seen[entry.ID] = true
				continue
			}
			if i, found := indices[entry.URL]; found {
				f := &c.Feeds[i]
				f.Name, f.Kind, f.AutoSync = entry.Name, entry.Kind, entry.AutoSync
				f.ExcludeKeywords = entry.ExcludeKeywords
				f.DisabledFeedRules = entry.DisabledFeedRules
				f.UseSubscriptionDNS = entry.UseSubscriptionDNS
				if !seen[entry.URL] {
					result.FeedsExisting++
				}
			} else {
				indices[entry.URL] = len(c.Feeds)
				c.Feeds = append(c.Feeds, Feed{
					ID: uniqueID(), Name: entry.Name, URL: entry.URL, Kind: entry.Kind, AutoSync: entry.AutoSync,
					ExcludeKeywords: entry.ExcludeKeywords, DisabledFeedRules: entry.DisabledFeedRules, UseSubscriptionDNS: entry.UseSubscriptionDNS,
				})
				result.FeedsAdded++
			}
			seen[entry.URL] = true
		}
		if running && supportsTUN(c.Engine) && c.clashFeed(c.Engine).ID == "" {
			return errors.New("备份中的内核需要先同步订阅，请停止代理后重新导入")
		}
		return nil
	}
}

func (a *app) importBackup(backup configBackup) (backupRestore, error) {
	return a.importReviewedBackup(backup, "")
}

func (a *app) importReviewedBackup(backup configBackup, expected string) (backupRestore, error) {
	d, err := backup.validate()
	if err != nil {
		return backupRestore{}, err
	}
	var result backupRestore
	a.hotkeyMu.Lock()
	defer a.hotkeyMu.Unlock()
	a.opMu.Lock()
	a.mu.Lock()
	running, revision := a.run != nil, a.revision
	a.mu.Unlock()
	if expected != "" && expected != backupState(revision, running) {
		a.opMu.Unlock()
		return backupRestore{}, errors.New("当前配置或运行状态已变化，请重新预览备份")
	}
	err = a.applyConfig(d.edit(running, &result), false)
	a.opMu.Unlock()
	if err != nil {
		return backupRestore{}, err
	}
	_ = a.reloadHotkeys(d.Hotkeys, false)
	return result, nil
}
