//go:build windows

package main

import (
	"errors"
	"fmt"
)

const (
	hotkeysReloadMessage = 0x8006 // WM_APP + 6
	wmHotkey             = 0x0312
	modNoRepeat          = 0x4000
)

var (
	registerHotkey   = user32.NewProc("RegisterHotKey")
	unregisterHotkey = user32.NewProc("UnregisterHotKey")
)

type hotkeyReload struct {
	settings HotkeySettings
	strict   bool
	result   chan error
}

func (a *app) reloadHotkeys(settings HotkeySettings, strict bool) error {
	a.mu.Lock()
	reload := a.hotkeyReload
	a.mu.Unlock()
	if reload == nil {
		return nil
	}
	return reload(settings, strict)
}

func (d *desktop) requestHotkeyReload(settings HotkeySettings, strict bool) error {
	request := hotkeyReload{settings, strict, make(chan error, 1)}
	select {
	case <-d.ctx.Done():
		return d.ctx.Err()
	case <-d.hotkeyDone:
		return errors.New("Windows 消息窗口已关闭")
	case d.hotkeyRequests <- request:
	}
	if ok, _, _ := user32.NewProc("PostMessageW").Call(d.hwnd, hotkeysReloadMessage, 0, 0); ok == 0 {
		select {
		case <-d.hotkeyRequests:
		default:
		}
		return errors.New("无法通知 Windows 重新注册快捷键")
	}
	select {
	case err := <-request.result:
		return err
	case <-d.ctx.Done():
		return d.ctx.Err()
	case <-d.hotkeyDone:
		return errors.New("Windows 消息窗口已关闭")
	}
}

func (d *desktop) registerHotkeys(next HotkeySettings, strict bool) error {
	previous := d.registeredHotkeys
	current, target := d.registeredHotkeys.bindings(), next.bindings()
	for i, field := range current {
		if *field != "" && *field != *target[i] {
			unregisterHotkey.Call(d.hwnd, uintptr(i+1))
			*field = ""
		}
	}
	var conflicts []error
	for i, field := range target {
		if *field == "" || *field == *current[i] {
			continue
		}
		mods, vk, _, _ := parseHotkey(*field)
		if ok, _, _ := registerHotkey.Call(d.hwnd, uintptr(i+1), uintptr(mods|modNoRepeat), uintptr(vk)); ok == 0 {
			conflicts = append(conflicts, fmt.Errorf("快捷键 %s 无法注册，可能已被其他程序占用或由 Windows 保留", *field))
			continue
		}
		*current[i] = *field
	}
	if strict && len(conflicts) > 0 {
		if err := d.registerHotkeys(previous, false); err != nil {
			conflicts = append(conflicts, err)
		}
	}
	return errors.Join(conflicts...)
}

func (d *desktop) handleHotkey(id int, key uintptr) {
	bindings := d.registeredHotkeys.bindings()
	if id < 1 || id > len(bindings) {
		return
	}
	mods, vk, _, _ := parseHotkey(*bindings[id-1])
	// A queued notification may refer to a binding that has just changed.
	if vk == 0 || uint32(key>>16) != vk || uint32(key)&0xf != mods {
		return
	}
	if id != hotkeyWindow {
		go d.app.runHotkey(id)
		return
	}
	visible, _, _ := user32.NewProc("IsWindowVisible").Call(d.hwnd)
	minimized, _, _ := user32.NewProc("IsIconic").Call(d.hwnd)
	if visible != 0 && minimized == 0 {
		d.windowProc(d.hwnd, 0x0010, 0, 0) // WM_CLOSE hides the window to the tray.
		return
	}
	d.show()
}
