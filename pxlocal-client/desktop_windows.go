//go:build windows

package main

import (
	"context"
	"fmt"
	"runtime"
	"unsafe"

	"github.com/zzl/go-win32api/v2/win32"
	"golang.org/x/sys/windows"
)

const (
	// Retain the window class for compatibility with previous builds.
	desktopClass         = "PxLocalDesktopWindow"
	appIconResource      = "APP"
	trayIconResource     = "TRAY"
	showDesktopMessage   = 0x8002 // WM_APP + 2
	stopDesktopMessage   = 0x8003
	webViewErrorMessage  = 0x8004
	trayMenuReadyMessage = 0x8005
)

type point struct{ X, Y int32 }
type rectangle struct{ Left, Top, Right, Bottom int32 }

type message struct {
	Window         uintptr
	ID             uint32
	WParam, LParam uintptr
	Time           uint32
	Point          point
	Private        uint32
}

type windowClass struct {
	Style                              uint32
	Procedure                          uintptr
	ClassExtra, WindowExtra            int32
	Instance, Icon, Cursor, Background uintptr
	MenuName, Name                     *uint16
}

type minMaxInfo struct {
	Reserved, MaxSize, MaxPosition, MinTrackSize, MaxTrackSize point
}

type desktop struct {
	hwnd, taskbarCreated uintptr
	app                  *app
	quit                 func()
	ctx                  context.Context
	url                  string
	tray                 trayIcon
	trayMenuReady        chan trayMenuSnapshot
	trayMenuPending      bool
	view                 desktopWebView
	hotkeyRequests       chan hotkeyReload
	hotkeyDone           chan struct{}
	registeredHotkeys    HotkeySettings
}

func runDesktop(ctx context.Context, a *app, url string, minimized bool, quit func()) error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	enableWindowDPI()
	win32.SetCurrentProcessExplicitAppUserModelID(windows.StringToUTF16Ptr("FlyxMesh.Desktop"))

	d := &desktop{app: a, quit: quit, ctx: ctx, url: url, trayMenuReady: make(chan trayMenuSnapshot, 1)}
	className := windows.StringToUTF16Ptr(desktopClass)
	title := windows.StringToUTF16Ptr(appName)
	instance, _, _ := windows.NewLazySystemDLL("kernel32.dll").NewProc("GetModuleHandleW").Call(0)
	bigIcon, releaseBigIcon := loadAppIcon(instance, appIconResource, win32.SM_CXICON, win32.SM_CYICON, 0)
	defer releaseBigIcon()
	smallIcon, releaseSmallIcon := loadAppIcon(instance, appIconResource, win32.SM_CXSMICON, win32.SM_CYSMICON, 0)
	defer releaseSmallIcon()
	cursor, _, _ := user32.NewProc("LoadCursorW").Call(0, 32512) // IDC_ARROW
	d.taskbarCreated, _, _ = user32.NewProc("RegisterWindowMessageW").Call(uintptr(unsafe.Pointer(windows.StringToUTF16Ptr("TaskbarCreated"))))
	class := windowClass{
		Procedure: windows.NewCallback(d.windowProc), Instance: instance, Icon: bigIcon,
		Cursor: cursor, Background: 6, Name: className, // COLOR_WINDOW + 1
	}
	registered, _, err := user32.NewProc("RegisterClassW").Call(uintptr(unsafe.Pointer(&class)))
	if registered == 0 {
		return fmt.Errorf("无法注册 %s 窗口: %w", appName, err)
	}
	defer user32.NewProc("UnregisterClassW").Call(uintptr(unsafe.Pointer(className)), instance)
	hwnd, _, err := user32.NewProc("CreateWindowExW").Call(0,
		uintptr(unsafe.Pointer(className)), uintptr(unsafe.Pointer(title)),
		0x00cf0000|0x02000000, 0, 0, 820, 560, 0, 0, instance, 0) // WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN
	if hwnd == 0 {
		return fmt.Errorf("无法创建 %s 窗口: %w", appName, err)
	}
	d.hwnd = hwnd
	if isElevated() {
		// Allow an ordinary launch to show the existing elevated instance.
		user32.NewProc("ChangeWindowMessageFilterEx").Call(hwnd, showDesktopMessage, 1, 0) // MSGFLT_ALLOW
	}
	defer user32.NewProc("DestroyWindow").Call(hwnd)
	defer d.view.close()
	sendMessage := user32.NewProc("SendMessageW")
	sendMessage.Call(hwnd, uintptr(win32.WM_SETICON), uintptr(win32.ICON_BIG), bigIcon)
	sendMessage.Call(hwnd, uintptr(win32.WM_SETICON), uintptr(win32.ICON_SMALL), smallIcon)
	centerWindow(hwnd)

	a.mu.Lock()
	theme := a.cfg.Theme
	a.mu.Unlock()
	if theme != "" {
		setTitleBarTheme(hwnd, theme == "dark")
	}

	trayHandle, releaseTrayIcon := loadAppIcon(instance, trayIconResource, win32.SM_CXSMICON, win32.SM_CYSMICON, smallIcon)
	defer releaseTrayIcon()
	d.tray = newTrayIcon(hwnd, trayHandle)
	if err := d.tray.add(); err != nil {
		return err
	}
	defer d.tray.remove()

	d.hotkeyRequests = make(chan hotkeyReload, 1)
	d.hotkeyDone = make(chan struct{})
	a.hotkeyMu.Lock()
	a.mu.Lock()
	a.hotkeyReload = d.requestHotkeyReload
	hotkeys := a.cfg.Settings.Hotkeys
	a.mu.Unlock()
	a.hotkeyMu.Unlock()
	_ = d.registerHotkeys(hotkeys, false)
	defer func() {
		close(d.hotkeyDone)
		a.mu.Lock()
		a.hotkeyReload = nil
		a.mu.Unlock()
		_ = d.registerHotkeys(HotkeySettings{}, false)
	}()

	stop := context.AfterFunc(ctx, func() {
		user32.NewProc("PostMessageW").Call(hwnd, stopDesktopMessage, 0, 0)
	})
	defer stop()
	if !minimized {
		d.show()
	}

	getMessage := user32.NewProc("GetMessageW")
	translate := user32.NewProc("TranslateMessage")
	dispatch := user32.NewProc("DispatchMessageW")
	var msg message
	for {
		result, _, err := getMessage.Call(uintptr(unsafe.Pointer(&msg)), 0, 0, 0)
		switch int32(result) {
		case 0:
			return nil
		case -1:
			return fmt.Errorf("Windows 消息循环失败: %w", err)
		}
		translate.Call(uintptr(unsafe.Pointer(&msg)))
		dispatch.Call(uintptr(unsafe.Pointer(&msg)))
	}
}

func loadAppIcon(instance uintptr, resource string, widthMetric, heightMetric win32.SYSTEM_METRICS_INDEX, fallback uintptr) (uintptr, func()) {
	width, _ := win32.GetSystemMetrics(widthMetric)
	height, _ := win32.GetSystemMetrics(heightMetric)
	icon, _ := win32.LoadImageW(win32.HINSTANCE(instance), windows.StringToUTF16Ptr(resource), win32.IMAGE_ICON, width, height, 0)
	if icon != 0 {
		return uintptr(icon), func() { win32.DestroyIcon(win32.HICON(icon)) }
	}
	if fallback == 0 {
		fallback, _, _ = user32.NewProc("LoadIconW").Call(0, 32512) // IDI_APPLICATION, shared handle
	}
	return fallback, func() {}
}

func (d *desktop) windowProc(hwnd uintptr, msg uint32, wParam, lParam uintptr) uintptr {
	switch msg {
	case wmHotkey:
		d.handleHotkey(int(wParam), lParam)
		return 0
	case hotkeysReloadMessage:
		select {
		case request := <-d.hotkeyRequests:
			request.result <- d.registerHotkeys(request.settings, request.strict)
		default:
		}
		return 0
	case trayMessage:
		switch lParam {
		case 0x202: // WM_LBUTTONUP
			d.show()
		case 0x205: // WM_RBUTTONUP
			d.prepareTrayMenu(hwnd)
		}
		return 0
	case trayMenuReadyMessage:
		select {
		case snapshot := <-d.trayMenuReady:
			if d.ctx.Err() == nil {
				trayMenu(d.app, hwnd, snapshot, d.show, d.showNodeSearch, d.quit)
			}
			d.trayMenuPending = false
		default:
		}
		return 0
	case showDesktopMessage:
		d.show()
		return 0
	case webViewErrorMessage:
		d.useBrowser()
		return 0
	case stopDesktopMessage:
		// End a nested native tray menu loop, if present.
		user32.NewProc("EndMenu").Call()
		user32.NewProc("PostQuitMessage").Call(0)
		return 0
	case 0x0010: // WM_CLOSE
		user32.NewProc("ShowWindow").Call(hwnd, 0) // SW_HIDE
		d.view.resize(hwnd)
		return 0
	case 0x0011: // WM_QUERYENDSESSION
		return 1
	case 0x0016: // WM_ENDSESSION
		if wParam != 0 {
			_ = d.app.shutdown()
			d.quit()
		}
		return 0
	case 0x0005, 0x0018: // WM_SIZE, WM_SHOWWINDOW
		d.view.resize(hwnd)
	case 0x0003: // WM_MOVE
		if d.view.controller != nil {
			d.view.controller.NotifyParentWindowPositionChanged()
		}
	case 0x0024: // WM_GETMINMAXINFO
		info := *(**minMaxInfo)(unsafe.Pointer(&lParam))
		width, height := scaled(hwnd, 820), scaled(hwnd, 560)
		if area, ok := workArea(hwnd); ok {
			width, height = min(width, area.Right-area.Left), min(height, area.Bottom-area.Top)
		}
		info.MinTrackSize = point{width, height}
		return 0
	case 0x02e0: // WM_DPICHANGED
		setWindowRect(hwnd, **(**rectangle)(unsafe.Pointer(&lParam)))
		return 0
	}
	if d.taskbarCreated != 0 && msg == uint32(d.taskbarCreated) {
		if err := d.tray.add(); err != nil {
			d.app.logs.add("ERROR", "", err.Error())
		}
		return 0
	}
	result, _, _ := user32.NewProc("DefWindowProcW").Call(hwnd, uintptr(msg), wParam, lParam)
	return result
}

func (d *desktop) show() {
	if d.ctx.Err() != nil {
		return
	}
	if d.view.failed {
		d.openControlPage()
		return
	}
	show := uintptr(5) // SW_SHOW
	if minimized, _, _ := user32.NewProc("IsIconic").Call(d.hwnd); minimized != 0 {
		show = 9 // SW_RESTORE
	}
	user32.NewProc("ShowWindow").Call(d.hwnd, show)
	if foreground, _, _ := user32.NewProc("SetForegroundWindow").Call(d.hwnd); foreground == 0 {
		user32.NewProc("FlashWindow").Call(d.hwnd, 1)
	}
	d.view.resize(d.hwnd)
	if !d.view.started {
		d.startWebView()
	}
}

func (d *desktop) useBrowser() {
	if d.view.failed {
		return
	}
	d.view.failed = true
	visible, _, _ := user32.NewProc("IsWindowVisible").Call(d.hwnd)
	user32.NewProc("ShowWindow").Call(d.hwnd, 0) // SW_HIDE
	d.view.close()
	if visible != 0 && d.ctx.Err() == nil {
		d.openControlPage()
	}
}

func enableWindowDPI() {
	setContext := user32.NewProc("SetProcessDpiAwarenessContext")
	if setContext.Find() == nil {
		if ok, _, _ := setContext.Call(^uintptr(3)); ok != 0 { // PER_MONITOR_AWARE_V2 (-4)
			return
		}
	}
	setAwareness := windows.NewLazySystemDLL("shcore.dll").NewProc("SetProcessDpiAwareness")
	if setAwareness.Find() == nil {
		if hr, _, _ := setAwareness.Call(2); hr == 0 { // PROCESS_PER_MONITOR_DPI_AWARE
			return
		}
	}
	user32.NewProc("SetProcessDPIAware").Call()
}

func scaled(hwnd uintptr, size int32) int32 {
	getDPI := user32.NewProc("GetDpiForWindow")
	if getDPI.Find() == nil {
		if dpi, _, _ := getDPI.Call(hwnd); dpi != 0 {
			return (size*int32(dpi) + 48) / 96
		}
	}
	return size
}

func centerWindow(hwnd uintptr) {
	area, ok := workArea(hwnd)
	if !ok {
		return
	}
	width := min(scaled(hwnd, 1000), area.Right-area.Left)
	height := min(scaled(hwnd, 680), area.Bottom-area.Top)
	left := area.Left + (area.Right-area.Left-width)/2
	top := area.Top + (area.Bottom-area.Top-height)/2
	setWindowRect(hwnd, rectangle{left, top, left + width, top + height})
}

func workArea(hwnd uintptr) (rectangle, bool) {
	monitor := win32.MonitorFromWindow(win32.HWND(hwnd), win32.MONITOR_DEFAULTTONEAREST)
	info := win32.MONITORINFO{CbSize: uint32(unsafe.Sizeof(win32.MONITORINFO{}))}
	ok := win32.GetMonitorInfoW(monitor, &info)
	return rectangle(info.RcWork), ok != 0
}

func setWindowRect(hwnd uintptr, rect rectangle) {
	user32.NewProc("SetWindowPos").Call(hwnd, 0, uintptr(rect.Left), uintptr(rect.Top),
		uintptr(rect.Right-rect.Left), uintptr(rect.Bottom-rect.Top), 0x0014) // SWP_NOZORDER | SWP_NOACTIVATE
}

func setTitleBarTheme(hwnd uintptr, dark bool) {
	setAttribute := windows.NewLazySystemDLL("dwmapi.dll").NewProc("DwmSetWindowAttribute")
	if setAttribute.Find() != nil {
		return
	}
	var value uint32
	if dark {
		value = 1
	}
	if hr, _, _ := setAttribute.Call(hwnd, 20, uintptr(unsafe.Pointer(&value)), 4); hr != 0 {
		setAttribute.Call(hwnd, 19, uintptr(unsafe.Pointer(&value)), 4) // Earlier Windows 10 builds.
	}
}
