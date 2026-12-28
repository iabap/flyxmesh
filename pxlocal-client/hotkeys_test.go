package main

import (
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
)

func TestParseHotkey(t *testing.T) {
	for _, test := range []struct {
		spec, canonical string
		mods, vk        uint32
	}{
		{"", "", 0, 0},
		{" WIN + shift + alt + cTrL + p ", "Ctrl+Alt+Shift+Win+P", 15, 'P'},
		{"ctrl+0", "Ctrl+0", 2, '0'},
		{"Alt+F1", "Alt+F1", 1, 0x70},
		{"Shift+F12", "Shift+F12", 4, 0x7b},
	} {
		mods, vk, canonical, err := parseHotkey(test.spec)
		if err != nil || mods != test.mods || vk != test.vk || canonical != test.canonical {
			t.Errorf("parseHotkey(%q) = %d %d %q %v", test.spec, mods, vk, canonical, err)
		}
	}
	for _, spec := range []string{"A", "F5", "Ctrl", "+A", "Ctrl+", "Ctrl++A", "Ctrl+ctrl+A",
		"Ctrl+A+Win", "Control+A", "Alt+F13", "Alt+F01", "Alt+F+1", "Ctrl+AA", "Win+é", "Ctrl+ſ", "ſhift+A"} {
		if _, _, _, err := parseHotkey(spec); err == nil {
			t.Errorf("accepted %q", spec)
		}
	}
}

func TestHotkeySettingsAndBackup(t *testing.T) {
	dir := t.TempDir()
	a := &app{cfg: defaults(), path: filepath.Join(dir, "pxlocal.json")}
	handler := a.controlHandler("local.test", "token", func() {})
	save := func(body string, authorize bool) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPost, "/api/hotkeys", strings.NewReader(body))
		req.Host = "local.test"
		if authorize {
			req.Header.Set("X-PxLocal-Token", "token")
		}
		res := httptest.NewRecorder()
		handler.ServeHTTP(res, req)
		return res
	}
	if res := save(`{}`, false); res.Code != 401 {
		t.Fatalf("token protection: %d", res.Code)
	}
	if res := save(`{"toggle_system_proxy":"alt+Ctrl+p","cycle_mode":"ctrl+ALT+P"}`, true); res.Code != 400 {
		t.Fatalf("duplicate shortcuts accepted: %d", res.Code)
	}
	if res := save(`{"toggle_system_proxy":"alt+Ctrl+p","toggle_window":"win+F2"}`, true); res.Code != 200 {
		t.Fatalf("save: %d %s", res.Code, res.Body)
	}
	want := HotkeySettings{ToggleSystemProxy: "Ctrl+Alt+P", ToggleWindow: "Win+F2"}
	if res := save(`{"previous":{},"toggle_window":"Win+F3"}`, true); res.Code != 400 || a.cfg.Settings.Hotkeys != want {
		t.Fatalf("stale shortcut edit overwrote current bindings: %d %s", res.Code, res.Body)
	}
	if res := save(`{"previous":{"toggle_system_proxy":"Ctrl+Alt+P","toggle_window":"Win+F2"},"toggle_system_proxy":"Ctrl+Alt+P","toggle_window":"Win+F2"}`, true); res.Code != 200 {
		t.Fatalf("saved baseline should match: %d %s", res.Code, res.Body)
	}
	cfg, err := loadConfig(a.path)
	if err != nil || cfg.Settings.Hotkeys != want {
		t.Fatalf("saved config: %+v %v", cfg.Settings.Hotkeys, err)
	}
	backup := a.exportBackup(false)
	if backup.Data.Hotkeys != want {
		t.Fatalf("backup omitted shortcuts: %+v", backup.Data.Hotkeys)
	}
	b := &app{cfg: defaults(), path: filepath.Join(dir, "restore.json")}
	if _, err := b.importBackup(backup); err != nil || b.cfg.Settings.Hotkeys != want {
		t.Fatalf("restore: %+v %v", b.cfg.Settings.Hotkeys, err)
	}
	for _, mode := range []string{"global", "direct", "rule"} {
		b.runHotkey(hotkeyCycleMode)
		if b.cfg.Mode != mode {
			t.Fatalf("mode after hotkey: %s, want %s", b.cfg.Mode, mode)
		}
	}
}
