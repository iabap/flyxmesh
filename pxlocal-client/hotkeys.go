package main

import (
	"errors"
	"fmt"
	"strconv"
	"strings"
)

type HotkeySettings struct {
	ToggleSystemProxy string `json:"toggle_system_proxy,omitempty"`
	CycleMode         string `json:"cycle_mode,omitempty"`
	ToggleTUN         string `json:"toggle_tun,omitempty"`
	ToggleWindow      string `json:"toggle_window,omitempty"`
}

const (
	hotkeySystemProxy = iota + 1
	hotkeyCycleMode
	hotkeyTUN
	hotkeyWindow
)

var hotkeyModifiers = [...]struct {
	name string
	mask uint32
}{{"Ctrl", 2}, {"Alt", 1}, {"Shift", 4}, {"Win", 8}}

func parseHotkey(spec string) (mods uint32, vk uint32, canonical string, err error) {
	spec = strings.TrimSpace(spec)
	if spec == "" {
		return 0, 0, "", nil
	}
	invalid := errors.New("请输入至少一个修饰键和一个 A–Z、0–9 或 F1–F12 主键")
	if strings.IndexFunc(spec, func(r rune) bool { return r > 127 }) >= 0 {
		return 0, 0, "", invalid
	}
	parts := strings.Split(spec, "+")
	for _, part := range parts[:len(parts)-1] {
		var mask uint32
		for _, mod := range hotkeyModifiers {
			if strings.EqualFold(strings.TrimSpace(part), mod.name) {
				mask = mod.mask
				break
			}
		}
		if mask == 0 || mods&mask != 0 {
			return 0, 0, "", invalid
		}
		mods |= mask
	}
	key := strings.ToUpper(strings.TrimSpace(parts[len(parts)-1]))
	if mods == 0 {
		return 0, 0, "", invalid
	}
	switch {
	case len(key) == 1 && (key[0] >= 'A' && key[0] <= 'Z' || key[0] >= '0' && key[0] <= '9'):
		vk = uint32(key[0])
	case strings.HasPrefix(key, "F"):
		n, e := strconv.Atoi(key[1:])
		if e != nil || n < 1 || n > 12 || key != "F"+strconv.Itoa(n) {
			return 0, 0, "", invalid
		}
		vk = 0x70 + uint32(n-1)
	default:
		return 0, 0, "", invalid
	}
	for _, mod := range hotkeyModifiers {
		if mods&mod.mask != 0 {
			canonical += mod.name + "+"
		}
	}
	return mods, vk, canonical + key, nil
}

func (s *HotkeySettings) bindings() [4]*string {
	return [4]*string{&s.ToggleSystemProxy, &s.CycleMode, &s.ToggleTUN, &s.ToggleWindow}
}

func (s *HotkeySettings) normalize() error {
	next := *s
	seen := make(map[string]bool)
	labels := [...]string{"开关系统代理", "轮切分流模式", "开关 TUN 代理", "显示 / 隐藏窗口"}
	for i, field := range next.bindings() {
		_, _, canonical, err := parseHotkey(*field)
		if err != nil {
			return fmt.Errorf("%s：%w", labels[i], err)
		}
		if canonical != "" && seen[canonical] {
			return fmt.Errorf("快捷键 %s 已绑定到其他动作", canonical)
		}
		*field = canonical
		seen[canonical] = true
	}
	*s = next
	return nil
}

func (a *app) storeHotkeys(next HotkeySettings, previous *HotkeySettings) error {
	if err := next.normalize(); err != nil {
		return err
	}
	a.hotkeyMu.Lock()
	defer a.hotkeyMu.Unlock()
	cfg, _ := a.routing()
	if previous != nil && *previous != cfg.Settings.Hotkeys {
		return errors.New("快捷键已变化，请还原后重新编辑")
	}
	if err := a.reloadHotkeys(next, true); err != nil {
		return err
	}
	if err := a.update(func(c *Config) error {
		c.Settings.Hotkeys = next
		return nil
	}); err != nil {
		_ = a.reloadHotkeys(cfg.Settings.Hotkeys, false)
		return err
	}
	return nil
}

func (a *app) runHotkey(action int) {
	_ = a.update(func(c *Config) error {
		switch action {
		case hotkeySystemProxy:
			c.Settings.SystemProxy = !c.Settings.SystemProxy
		case hotkeyCycleMode:
			c.Mode = map[string]string{"rule": "global", "global": "direct", "direct": "rule"}[c.Mode]
		case hotkeyTUN:
			if !processElevated() || !supportsTUN(c.Engine) {
				return errors.New("当前无法启用 TUN")
			}
			c.Settings.TUN = !c.Settings.TUN
		}
		return nil
	})
}
