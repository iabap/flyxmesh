package main

import (
	"fmt"
	"slices"
	"strings"
	"time"
)

// Only aggregate counts and settings intended for display may leave this
// endpoint. In particular, don't include profile names, URLs or rule contents.
type backupSnapshot struct {
	Engine            string `json:"engine"`
	Mode              string `json:"mode"`
	HTTPPort          int    `json:"http_port"`
	SOCKSPort         int    `json:"socks_port"`
	AllowLAN          bool   `json:"allow_lan"`
	CustomRules       int    `json:"custom_rules"`
	Manual            int    `json:"manual"`
	Feeds             int    `json:"feeds"`
	RuleFallback      string `json:"rule_fallback"`
	DelayKind         string `json:"delay_kind"`
	AutoFailover      bool   `json:"auto_failover"`
	InterruptOnSwitch bool   `json:"interrupt_on_switch"`
	Bypass            int    `json:"bypass"`
	Hotkeys           int    `json:"hotkeys"`
}

type backupPreview struct {
	backupRestore
	State           string         `json:"state"`
	Running         bool           `json:"running"`
	IncludesSecrets bool           `json:"includes_secrets"`
	ExportedAt      time.Time      `json:"exported_at"`
	RulesChanged    bool           `json:"rules_changed"`
	ManualChanged   bool           `json:"manual_changed"`
	FeedsChanged    bool           `json:"feeds_changed"`
	DelayChanged    bool           `json:"delay_changed"`
	BypassChanged   bool           `json:"bypass_changed"`
	HotkeysChanged  bool           `json:"hotkeys_changed"`
	Before          backupSnapshot `json:"before"`
	After           backupSnapshot `json:"after"`
}

func backupState(revision uint64, running bool) string {
	return fmt.Sprintf("%d:%t", revision, running)
}

func summarizeBackup(c Config) backupSnapshot {
	s := backupSnapshot{
		Engine: c.Engine, Mode: c.Mode, HTTPPort: c.HTTPPort, SOCKSPort: c.SOCKSPort,
		AllowLAN: c.AllowLAN, CustomRules: len(c.CustomRules), Feeds: len(c.Feeds),
		RuleFallback: c.RuleFallback, AutoFailover: c.AutoFailover, InterruptOnSwitch: c.InterruptOnSwitch,
	}
	switch target := effectiveDelayURL(c.DelayTestURL); target {
	case defaultDelayURL:
		s.DelayKind = "gstatic"
	case "https://cp.cloudflare.com/generate_204":
		s.DelayKind = "cloudflare"
	default:
		s.DelayKind = "https"
		if strings.HasPrefix(target, "http://") {
			s.DelayKind = "http"
		}
	}
	if c.Settings.ProxyBypass != "" {
		s.Bypass = strings.Count(c.Settings.ProxyBypass, ";") + 1
	}
	for _, key := range c.Settings.Hotkeys.bindings() {
		if *key != "" {
			s.Hotkeys++
		}
	}
	for _, p := range c.Profiles {
		if p.Feed == "" {
			s.Manual++
		}
	}
	return s
}

func (a *app) previewBackup(backup configBackup) (backupPreview, error) {
	d, err := backup.validate()
	if err != nil {
		return backupPreview{}, err
	}
	a.mu.Lock()
	current, revision, running := a.cfg, a.revision, a.run != nil
	a.mu.Unlock()

	var result backupRestore
	next, err := a.prepareConfig(current, d.edit(running, &result))
	if err != nil {
		return backupPreview{}, err
	}
	return backupPreview{
		backupRestore: result, State: backupState(revision, running), Running: running,
		IncludesSecrets: backup.IncludesSecrets, ExportedAt: backup.ExportedAt,
		RulesChanged:   !slices.Equal(current.CustomRules, next.CustomRules),
		ManualChanged:  result.Profiles > 0 && !slices.Equal(current.Profiles, next.Profiles),
		FeedsChanged:   !slices.EqualFunc(current.Feeds, next.Feeds, sameBackupFeed),
		DelayChanged:   effectiveDelayURL(current.DelayTestURL) != effectiveDelayURL(next.DelayTestURL),
		BypassChanged:  current.Settings.ProxyBypass != next.Settings.ProxyBypass,
		HotkeysChanged: current.Settings.Hotkeys != next.Settings.Hotkeys,
		Before:         summarizeBackup(current), After: summarizeBackup(next),
	}, nil
}

// Compare the settings restored by backupData.edit, ignoring live feed caches and timestamps.
func sameBackupFeed(a, b Feed) bool {
	return a.ID == b.ID && a.Name == b.Name && a.URL == b.URL && a.Kind == b.Kind &&
		a.AutoSync == b.AutoSync && a.UseSubscriptionDNS == b.UseSubscriptionDNS &&
		slices.Equal(a.ExcludeKeywords, b.ExcludeKeywords) && slices.Equal(a.DisabledFeedRules, b.DisabledFeedRules)
}
