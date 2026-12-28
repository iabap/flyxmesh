package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

func TestBackupEndpoints(t *testing.T) {
	const online = "https://feed.invalid/example?token=synthetic"
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "pxlocal.json")}
	a.cfg.Profiles = []Profile{
		{ID: uniqueID(), Name: "Manual", Host: "node.invalid", Port: 443, Username: "test", Password: "fixture-password"},
		{ID: uniqueID(), Name: "Synced", Host: "synced.invalid", Port: 443, Feed: "source"},
	}
	a.cfg.Feeds = []Feed{{ID: "source", Name: "Online", URL: online, Kind: "mihomo", YAML: "cached-version", AutoSync: true},
		{ID: "offline", Name: "Offline", Kind: "mihomo", YAML: "offline-version"}}
	a.cfg.Settings = Settings{AutoStart: true, EnvVars: true, SystemProxy: true, TUN: true, ProxyBypass: "localhost"}
	handler := a.controlHandler("localhost", "synthetic-token", func() {})
	request := func(method, path, body string, authorized bool) *httptest.ResponseRecorder {
		t.Helper()
		req := httptest.NewRequest(method, path, strings.NewReader(body))
		req.Host = "localhost"
		if authorized {
			req.Header.Set("X-PxLocal-Token", "synthetic-token")
		}
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, req)
		return w
	}
	for _, endpoint := range []string{"backup-export", "backup-preview", "backup-import", "core-versions"} {
		method := http.MethodPost
		if endpoint == "core-versions" {
			method = http.MethodGet
		}
		if w := request(method, "/api/"+endpoint, "{}", false); w.Code != http.StatusUnauthorized {
			t.Errorf("%s without token: %d", endpoint, w.Code)
		}
	}
	if w := request(http.MethodGet, "/api/state", "", true); strings.Contains(w.Body.String(), "core_versions") {
		t.Fatal("state unexpectedly included core versions")
	}
	if w := request(http.MethodGet, "/api/core-versions", "", true); w.Code != 200 || !strings.Contains(w.Body.String(), `"https":"内置"`) {
		t.Fatalf("core versions: %d %s", w.Code, w.Body)
	}
	var backups [2]configBackup
	for i := range backups {
		w := request(http.MethodPost, "/api/backup-export", `{"include_secrets":`+strconv.FormatBool(i == 1)+`}`, true)
		if w.Code != 200 {
			t.Fatalf("export: %d", w.Code)
		}
		if err := json.Unmarshal(w.Body.Bytes(), &backups[i]); err != nil {
			t.Fatal(err)
		}
		for _, forbidden := range []string{"cached-version", "offline-version", "synced.invalid", "system_proxy", "env_vars", "auto_start", "tun"} {
			if strings.Contains(w.Body.String(), forbidden) {
				t.Errorf("export unexpectedly contains %q", forbidden)
			}
		}
		if i == 0 {
			for _, forbidden := range []string{"profiles", "feeds", "node.invalid", "feed.invalid", "fixture-password"} {
				if strings.Contains(w.Body.String(), forbidden) {
					t.Errorf("redacted export contains %q", forbidden)
				}
			}
		}
	}
	full := backups[1]
	if full.Format != backupFormat || full.Version != backupVersion || full.ExportedAt.IsZero() ||
		!full.IncludesSecrets || len(full.Data.Profiles) != 1 || full.Data.Profiles[0].Password != "fixture-password" ||
		len(full.Data.Feeds) != 1 || full.Data.Feeds[0].URL != online {
		t.Fatal("complete export did not retain the manual node and online subscription")
	}
	full.Data.Engine = "singbox"
	full.Data.Feeds = []backupFeed{{Name: "Duplicate", URL: "https://new-feed.invalid/fixture", Kind: "mihomo"},
		{Name: "New", URL: "https://NEW-FEED.invalid/fixture#ignored", Kind: "mihomo"}, {Name: "Updated", URL: online, Kind: "mihomo"}}
	full.Data.CustomRules = []CustomRule{{Type: "process-name", Value: " Cursor.exe ", Action: "direct", Enabled: true}}
	full.Data.DelayTestURL, full.Data.AutoFailover = "https://DELAY.example.com/test#fragment", true
	body, _ := json.Marshal(full)
	injected := strings.Replace(string(body), `"data":{`, `"data":{"system_proxy":true,"env_vars":true,"auto_start":true,"tun":true,`, 1)

	a.cfg.Settings = Settings{TUN: true}
	preview := request(http.MethodPost, "/api/backup-preview", injected, true)
	var plan backupPreview
	if preview.Code != 200 || json.Unmarshal(preview.Body.Bytes(), &plan) != nil || plan.State == "" ||
		!plan.IncludesSecrets || plan.Before.Manual != 1 || plan.After.Manual != 1 || plan.Before.Feeds != 2 ||
		plan.After.Feeds != 3 || plan.After.Engine != "singbox" || !plan.RulesChanged || plan.After.CustomRules != 1 {
		t.Fatalf("unexpected preview: %d %s", preview.Code, preview.Body)
	}
	for _, forbidden := range []string{"fixture-password", "node.invalid", "feed.invalid", "token=", "Cursor.exe", "delay.example.com", "Online", "Updated"} {
		if strings.Contains(preview.Body.String(), forbidden) {
			t.Fatalf("preview leaked %q", forbidden)
		}
	}
	if a.cfg.Engine != "https" || len(a.cfg.Feeds) != 2 || a.cfg.Feeds[0].Name != "Online" || a.revision != 0 {
		t.Fatal("preview unexpectedly changed live config")
	}
	response := request(http.MethodPost, "/api/backup-import", injected, true)
	var result backupRestore
	if response.Code != 200 || json.Unmarshal(response.Body.Bytes(), &result) != nil {
		t.Fatalf("import: %d %s", response.Code, response.Body)
	}
	if result != (backupRestore{CustomRules: 1, Profiles: 1, FeedsAdded: 1, FeedsExisting: 1}) {
		t.Fatalf("unexpected summary: %+v", result)
	}
	if plan.backupRestore != result {
		t.Fatal("preview and commit differ")
	}
	req := httptest.NewRequest(http.MethodPost, "/api/backup-import", strings.NewReader(injected))
	req.Host = "localhost"
	req.Header.Set("X-PxLocal-Token", "synthetic-token")
	req.Header.Set("X-PxLocal-Backup-State", plan.State)
	stale := httptest.NewRecorder()
	handler.ServeHTTP(stale, req)
	if stale.Code != http.StatusBadRequest || !strings.Contains(stale.Body.String(), "重新预览") {
		t.Fatal("restore accepted a stale preview")
	}
	cfg, _ := a.routing()
	if exported := a.exportBackup(false).Data; exported.DelayTestURL != "https://delay.example.com/test" ||
		!exported.AutoFailover || len(exported.CustomRules) != 1 || exported.CustomRules[0].Type != "process_name" ||
		exported.CustomRules[0].Value != "Cursor.exe" {
		t.Fatalf("restored settings missing from backup: %+v", exported)
	}
	if cfg.Engine != "singbox" || cfg.Settings != (Settings{ProxyBypass: "localhost"}) || len(cfg.Profiles) != 2 ||
		len(cfg.Feeds) != 3 || cfg.Feeds[0].ID != "source" || cfg.Feeds[0].YAML != "cached-version" ||
		cfg.Feeds[0].Name != "Updated" || cfg.Feeds[2].Name != "New" || cfg.Feeds[2].YAML != "" {
		t.Fatal("restore did not preserve cache IDs, merge entries and guard system settings")
	}
	result, err := a.importBackup(full)
	if err != nil || result.FeedsAdded != 0 || result.FeedsExisting != 2 {
		t.Fatalf("reimport should be idempotent: %+v %v", result, err)
	}
	if w := request(http.MethodGet, "/api/diagnostics", "", true); w.Code != 200 ||
		strings.Contains(w.Body.String(), "feed.invalid") || strings.Contains(w.Body.String(), "fixture-password") ||
		!strings.Contains(w.Body.String(), "内置 HTTPS 版本 内置") {
		t.Fatal("diagnostics omitted version data or exposed credentials")
	}
	if w := request(http.MethodPost, "/api/backup-import", strings.Repeat(" ", maxJSON)+string(body), true); w.Code != 400 {
		t.Fatalf("oversize backup: %d", w.Code)
	}
}

func TestBackupPreviewHidesSettingsEvenWhenCountsMatch(t *testing.T) {
	a := &app{cfg: defaults()}
	a.cfg.Settings.Hotkeys.ToggleWindow = "Win+F2"
	a.cfg.Settings.ProxyBypass = "old-private.test"
	a.cfg.DelayTestURL = "https://speed.example.com/204?sig=old-private"
	backup := a.exportBackup(true)
	backup.Data.DelayTestURL = "https://speed.example.com/204?sig=new-private"
	backup.Data.ProxyBypass = "new-private.test"
	backup.Data.Hotkeys.ToggleWindow = "Win+F3"
	backup.Data.RuleFallback = "direct"
	backup.Data.AutoFailover = true
	backup.Data.InterruptOnSwitch = true
	plan, err := a.previewBackup(backup)
	if err != nil || !plan.DelayChanged || !plan.BypassChanged || !plan.HotkeysChanged ||
		plan.Before.DelayKind != "https" || plan.After.DelayKind != "https" ||
		plan.Before.Bypass != 1 || plan.After.Bypass != 1 || plan.Before.Hotkeys != 1 || plan.After.Hotkeys != 1 ||
		!plan.After.AutoFailover || !plan.After.InterruptOnSwitch || plan.After.RuleFallback != "direct" {
		t.Fatalf("unexpected settings summary: %+v %v", plan, err)
	}
	data, err := json.Marshal(plan)
	if err != nil || strings.Contains(string(data), "private") || strings.Contains(string(data), "speed.example.com") ||
		strings.Contains(string(data), "Win+") {
		t.Fatal("preview exposed a setting value")
	}
	a.cfg.DelayTestURL = ""
	backup.Data.DelayTestURL = defaultDelayURL
	if plan, err = a.previewBackup(backup); err != nil || plan.DelayChanged || plan.After.DelayKind != "gstatic" {
		t.Fatalf("explicit default considered a change: %+v %v", plan, err)
	}
}

func TestBackupPreviewSkippedEntriesAndRuntimeChange(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "pxlocal.json")}
	known, missing := uniqueID(), uniqueID()
	a.cfg.Feeds = []Feed{{ID: known, Name: "Offline"}}
	backup := a.exportBackup(true)
	backup.Data.Feeds = []backupFeed{
		{ID: known, ExcludeKeywords: []string{"hidden"}},
		{ID: missing, ExcludeKeywords: []string{"hidden"}},
		{ID: missing, ExcludeKeywords: []string{"test"}},
	}
	backup.Data.MobileProfiles = []json.RawMessage{json.RawMessage(`{"protocol":"vless"}`)}
	backup.Data.AllowLAN = true
	preview, err := a.previewBackup(backup)
	if err != nil || preview.FeedsExisting != 1 || preview.FeedsAdded != 0 || preview.SkippedOfflineFeeds != 1 ||
		preview.SkippedProfiles != 1 || preview.Before.AllowLAN || !preview.After.AllowLAN || preview.RulesChanged {
		t.Fatalf("unexpected preview for mixed backup: %+v %v", preview, err)
	}
	if _, err := a.importReviewedBackup(backup, backupState(a.revision, true)); err == nil {
		t.Fatal("accepted a changed proxy state")
	}
	if _, err := os.Stat(a.path); !os.IsNotExist(err) || a.cfg.AllowLAN || len(a.cfg.Feeds[0].ExcludeKeywords) != 0 {
		t.Fatal("preview or aborted restore mutated config")
	}
	backup.Data.Feeds[0].ExcludeKeywords = []string{"/(synthetic-secret/"}
	if _, err := a.previewBackup(backup); err == nil || strings.Contains(err.Error(), "synthetic-secret") {
		t.Fatal("invalid or sensitive filter was accepted or echoed")
	}
	backup.Data.Feeds = nil
	backup.IncludesSecrets = false
	if _, err := a.previewBackup(backup); err == nil {
		t.Fatal("redacted backup should not carry mobile profiles")
	}
}

func TestBackupValidationAndRunningPorts(t *testing.T) {
	listeners, err := reservePorts(0, 0)
	if err != nil {
		t.Fatal(err)
	}
	cfg := defaults()
	cfg.HTTPPort, cfg.SOCKSPort = listenerPort(listeners[0]), listenerPort(listeners[1])
	closeListeners(listeners)
	dir := t.TempDir()
	a := &app{cfg: cfg, path: filepath.Join(dir, "pxlocal.json"),
		platform: platform{backupPath: filepath.Join(dir, "proxy-backup.json")}}
	if err := a.setRunning(true); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = a.shutdown() })
	original, _ := a.routing()
	for name, edit := range map[string]func(*configBackup){
		"format":   func(b *configBackup) { b.Format = "wrong" },
		"version":  func(b *configBackup) { b.Version++ },
		"engine":   func(b *configBackup) { b.Data.Engine = "" },
		"mode":     func(b *configBackup) { b.Data.Mode = "wrong" },
		"ports":    func(b *configBackup) { b.Data.HTTPPort = 0 },
		"theme":    func(b *configBackup) { b.Data.Theme = "wrong" },
		"fallback": func(b *configBackup) { b.Data.RuleFallback = "wrong" },
		"bypass":   func(b *configBackup) { b.Data.ProxyBypass = "bad value" },
		"rules":    func(b *configBackup) { b.Data.CustomRules = []CustomRule{{Type: "wrong"}} },
		"feed":     func(b *configBackup) { b.Data.Feeds = []backupFeed{{URL: "file:///fixture"}} },
		"profile": func(b *configBackup) {
			b.Data.Profiles = []Profile{{ID: "manual", Host: "node.invalid", Port: 443, Username: "test"}}
		},
	} {
		t.Run(name, func(t *testing.T) {
			b := a.exportBackup(true)
			edit(&b)
			if _, err := a.previewBackup(b); err == nil {
				t.Fatal("preview accepted invalid backup")
			}
			if _, err := a.importBackup(b); err == nil {
				t.Fatal("accepted invalid backup")
			}
		})
	}
	b := a.exportBackup(false)
	b.Data.HTTPPort, b.Data.SOCKSPort = original.SOCKSPort, original.HTTPPort
	b.Data.Mode = "direct"
	plan, err := a.previewBackup(b)
	if err != nil || !plan.Running || !plan.PortsKeptRunning || plan.After.HTTPPort != original.HTTPPort ||
		plan.After.SOCKSPort != original.SOCKSPort || plan.Before.Mode != original.Mode || plan.After.Mode != "direct" {
		t.Fatalf("invalid plan for running proxy: %+v, %v", plan, err)
	}
	result, err := a.importReviewedBackup(b, plan.State)
	cfg, _ = a.routing()
	if err != nil || !result.PortsKeptRunning || cfg.HTTPPort != original.HTTPPort ||
		cfg.SOCKSPort != original.SOCKSPort || cfg.Mode != "direct" || a.run == nil {
		t.Fatalf("restore while running: %+v %v", result, err)
	}
}

func TestXrayGroupBackupRoundTrip(t *testing.T) {
	a := xrayGroupFixture(t, testXrayGroupsYAML)
	a.cfg.XrayGroups = map[string]string{"节点选择": "East", "AI 服务": "节点选择"}
	for _, secrets := range []bool{false, true} {
		backup := a.exportBackup(secrets)
		target := xrayGroupFixture(t, testXrayGroupsYAML)
		if _, err := target.importBackup(backup); err != nil {
			t.Fatal(err)
		}
		cfg, err := loadConfig(target.path)
		if err != nil {
			t.Fatal(err)
		}
		proxies, _ := target.xrayPolicyGroups(cfg)
		if proxies["节点选择"].Now != "East" || proxies["AI 服务"].Now != "节点选择" {
			t.Fatalf("restored preferences with include_secrets=%t: %+v", secrets, cfg.XrayGroups)
		}
	}
}
