//go:build windows

package main

import (
	"fmt"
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

func trayMenu(a *app, hwnd uintptr, show, quit func()) {
	menu, _, _ := user32.NewProc("CreatePopupMenu").Call()
	if menu == 0 {
		return
	}
	defer user32.NewProc("DestroyMenu").Call(menu)
	appendMenu := user32.NewProc("AppendMenuW")
	add := func(id uintptr, label string, marked bool, disabled bool) {
		var flags uintptr
		if marked {
			flags |= 8 // MF_CHECKED
		}
		if disabled {
			flags |= 1 // MF_GRAYED
		}
		appendMenu.Call(menu, flags, id, uintptr(unsafe.Pointer(windows.StringToUTF16Ptr(label))))
	}
	a.mu.Lock()
	running, switching, mode, auto, engine := a.run != nil, a.switching, a.cfg.Mode, a.cfg.Settings.AutoStart, a.cfg.Engine
	a.mu.Unlock()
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
	add(6, "开机自启", auto, switching)
	add(7, "退出并恢复系统代理", false, false)

	var cursor point
	user32.NewProc("GetCursorPos").Call(uintptr(unsafe.Pointer(&cursor)))
	user32.NewProc("SetForegroundWindow").Call(hwnd)
	id, _, _ := user32.NewProc("TrackPopupMenu").Call(menu, 0x0102, uintptr(cursor.X), uintptr(cursor.Y), 0, hwnd, 0)
	user32.NewProc("PostMessageW").Call(hwnd, 0, 0, 0)
	switch id {
	case 1:
		show()
	case 7:
		quit()
	case 2, 3, 4, 5, 6, 8, 9, 10, 11:
		go trayAction(a, id, running)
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
	case 8, 9, 10, 11:
		engines := [...]string{"https", "mihomo", "singbox", "xray"}
		err = a.action("engine", actionInput{Engine: engines[id-8]})
	}
	if err != nil {
		reportError(err.Error())
	}
}
