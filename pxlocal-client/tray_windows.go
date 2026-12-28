//go:build windows

package main

import (
	"context"
	"fmt"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

// NOTIFYICONDATAW version 1 ends after the 64-character tooltip.
type trayIcon struct {
	Size                uint32
	Window              uintptr
	ID, Flags, Callback uint32
	Icon                uintptr
	Tip                 [64]uint16
}

const trayMessage = 0x8001 // WM_APP + 1

var notifyIcon = shell32.NewProc("Shell_NotifyIconW")

func newTrayIcon(hwnd, handle uintptr) trayIcon {
	icon := trayIcon{Window: hwnd, ID: 1, Flags: 7, Callback: trayMessage, Icon: handle}
	icon.Size = uint32(unsafe.Offsetof(icon.Tip) + unsafe.Sizeof(icon.Tip))
	copy(icon.Tip[:], windows.StringToUTF16(appName))
	return icon
}

func (icon *trayIcon) add() error {
	added, _, err := notifyIcon.Call(0, uintptr(unsafe.Pointer(icon)))
	if added == 0 {
		return fmt.Errorf("无法添加 Windows 托盘图标: %w", err)
	}
	return nil
}

func (icon *trayIcon) remove() {
	notifyIcon.Call(2, uintptr(unsafe.Pointer(icon)))
}

type trayMenuSnapshot struct {
	cursor                       point
	cfg                          Config
	running, switching, elevated bool
	nodes                        trayNodeMenu
}

func (d *desktop) prepareTrayMenu(hwnd uintptr) {
	if d.trayMenuPending {
		return
	}
	d.trayMenuPending = true
	var cursor point
	user32.NewProc("GetCursorPos").Call(uintptr(unsafe.Pointer(&cursor)))
	go func() {
		a := d.app
		a.mu.Lock()
		cfg, run, switching := a.cfg, a.run, a.switching
		a.mu.Unlock()
		snapshot := trayMenuSnapshot{
			cursor: cursor, cfg: cfg, running: run != nil, switching: switching, elevated: processElevated(),
			nodes: emptyTrayNodeMenu(),
		}
		if !switching {
			snapshot.nodes = a.trayNodes(d.ctx, cfg, run)
		}
		select {
		case d.trayMenuReady <- snapshot:
			user32.NewProc("PostMessageW").Call(hwnd, trayMenuReadyMessage, 0, 0)
		case <-d.ctx.Done():
		}
	}()
}

func trayMenu(a *app, hwnd uintptr, snapshot trayMenuSnapshot, show, search, quit func()) {
	const nodeStart = 100
	createMenu := user32.NewProc("CreatePopupMenu")
	destroyMenu := user32.NewProc("DestroyMenu")
	menu, _, _ := createMenu.Call()
	if menu == 0 {
		return
	}
	defer destroyMenu.Call(menu)
	appendMenu := user32.NewProc("AppendMenuW")
	appendLabel := func(target, flags, id uintptr, label string) uintptr {
		label = strings.NewReplacer("&", "&&", "\x00", "", "\t", " ", "\r", " ", "\n", " ").Replace(label)
		ok, _, _ := appendMenu.Call(target, flags, id, uintptr(unsafe.Pointer(windows.StringToUTF16Ptr(label))))
		return ok
	}
	addTo := func(target, id uintptr, label string, marked bool, disabled bool) {
		var flags uintptr
		if marked {
			flags |= 8 // MF_CHECKED
		}
		if disabled {
			flags |= 1 // MF_GRAYED
		}
		appendLabel(target, flags, id, label)
	}
	add := func(id uintptr, label string, marked, disabled bool) { addTo(menu, id, label, marked, disabled) }
	running, switching := snapshot.running, snapshot.switching
	mode, engine, settings := snapshot.cfg.Mode, snapshot.cfg.Engine, snapshot.cfg.Settings
	add(1, "打开主窗口", false, false)
	switch {
	case switching:
		add(2, "代理切换中…", false, true)
	case running:
		add(2, "停止代理", false, false)
	default:
		add(2, "启动代理", false, false)
	}
	appendMenu.Call(menu, 0x800, 0, 0) // MF_SEPARATOR
	add(8, "内置 HTTPS", engine == "https", switching)
	add(9, "Mihomo", engine == "mihomo", switching)
	add(10, "sing-box", engine == "singbox", switching)
	add(11, "Xray", engine == "xray", switching)
	appendMenu.Call(menu, 0x800, 0, 0)
	add(3, "规则分流", mode == "rule", switching)
	add(4, "全局代理", mode == "global", switching)
	add(5, "全局直连", mode == "direct", switching)
	appendMenu.Call(menu, 0x800, 0, 0)
	add(12, "系统代理", settings.SystemProxy, switching)
	tunLabel, tunDisabled := trayTUNState(engine, snapshot.elevated, switching)
	add(13, tunLabel, settings.TUN, tunDisabled)
	if submenu, _, _ := createMenu.Call(); submenu != 0 {
		for i, node := range snapshot.nodes.items {
			addTo(submenu, nodeStart+uintptr(i), node.label, node.checked, node.disabled)
		}
		appendMenu.Call(submenu, 0x800, 0, 0)
		addTo(submenu, 14, "搜索全部节点…", false, false)
		if appendLabel(menu, 0x10, submenu, snapshot.nodes.title) == 0 { // MF_POPUP
			destroyMenu.Call(submenu)
		}
	}
	appendMenu.Call(menu, 0x800, 0, 0)
	add(6, "开机自启", settings.AutoStart, switching)
	add(7, "退出并恢复系统代理", false, false)

	cursor := snapshot.cursor
	user32.NewProc("SetForegroundWindow").Call(hwnd)
	id, _, _ := user32.NewProc("TrackPopupMenu").Call(menu, 0x0102, uintptr(cursor.X), uintptr(cursor.Y), 0, hwnd, 0)
	user32.NewProc("PostMessageW").Call(hwnd, 0, 0, 0)
	switch id {
	case 1:
		show()
	case 14:
		search()
	case 7:
		quit()
	case 2, 3, 4, 5, 6, 8, 9, 10, 11, 12, 13:
		go trayAction(a, id, running)
	default:
		if id >= nodeStart && id-nodeStart < uintptr(len(snapshot.nodes.items)) {
			if node := snapshot.nodes.items[id-nodeStart]; !node.disabled {
				go traySelectNode(a, snapshot.nodes.action, node.input)
			}
		}
	}
}

func trayAction(a *app, id uintptr, running bool) {
	var err error
	switch id {
	case 2:
		err = a.setRunning(!running)
	case 3, 4, 5:
		modes := [...]string{"rule", "global", "direct"}
		err = a.update(func(c *Config) error { c.Mode = modes[id-3]; return nil })
	case 6:
		err = a.update(func(c *Config) error { c.Settings.AutoStart = !c.Settings.AutoStart; return nil })
	case 12:
		err = a.update(func(c *Config) error { c.Settings.SystemProxy = !c.Settings.SystemProxy; return nil })
	case 13:
		err = a.update(func(c *Config) error { c.Settings.TUN = !c.Settings.TUN; return nil })
	case 8, 9, 10, 11:
		engines := [...]string{"https", "mihomo", "singbox", "xray"}
		err = a.action("engine", actionInput{Engine: engines[id-8]})
	}
	if err != nil {
		reportError(displayError(err))
	}
}

func traySelectNode(a *app, action string, input actionInput) {
	var err error
	if action == "mihomo-select" {
		_, err = a.mihomoAction(context.Background(), action, input)
	} else {
		err = a.action(action, input)
	}
	if err != nil {
		reportError(displayError(err))
	}
}
