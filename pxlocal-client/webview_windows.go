//go:build windows

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"unsafe"

	"github.com/wailsapp/go-webview2/webviewloader"
	"github.com/zzl/go-com/com"
	"github.com/zzl/go-webview2/wv2"
	"github.com/zzl/go-win32api/v2/win32"
)

type desktopWebView struct {
	controller    *wv2.ICoreWebView2Controller
	cleanupCOM    func()
	tempDir       string
	started       bool
	failed        bool
	pageReady     bool
	searchPending bool
}

// A minimized launch may not have created the controller yet. Keep the command
// until the local document is ready, including on the system-browser fallback.
func (d *desktop) showNodeSearch() {
	d.view.searchPending = true
	d.show()
	if !d.view.pageReady || d.view.failed || d.ctx.Err() != nil || d.view.controller == nil {
		return
	}
	defer com.NewScope().Leave()
	var view *wv2.ICoreWebView2
	if hr := d.view.controller.GetCoreWebView2(&view); hr.FAILED() || view == nil {
		d.view.searchPending = false
		return
	}
	defer view.Release()
	d.sendNodeSearch(view)
}

func (d *desktop) sendNodeSearch(view *wv2.ICoreWebView2) {
	if !d.view.searchPending || d.ctx.Err() != nil {
		return
	}
	d.view.searchPending = false
	d.view.controller.MoveFocus(wv2.COREWEBVIEW2_MOVE_FOCUS_REASON.COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC)
	if hr := view.PostWebMessageAsString("search-nodes"); hr.FAILED() {
		d.app.logs.add("WARN", "", "未能定位节点搜索框，请在主窗口打开「代理节点」")
	}
}

func (d *desktop) openControlPage() {
	url := d.url
	if d.view.searchPending {
		d.view.searchPending = false
		url = strings.Replace(url, "/#", "/?view=nodes#", 1)
	}
	openBrowser(url)
}

func (d *desktop) startWebView() {
	d.view.started = true
	if _, err := webviewloader.GetAvailableCoreWebView2BrowserVersionString(""); err != nil {
		d.webViewFailed("未找到可用的 WebView2 Runtime")
		return
	}
	if hr := win32.CoInitializeEx(nil, win32.COINIT_APARTMENTTHREADED); win32.FAILED(hr) {
		d.webViewFailed(fmt.Sprintf("初始化 COM 失败 (0x%08x)", uint32(hr)))
		return
	}
	com.InitializeContext()
	d.view.cleanupCOM = func() {
		com.UninitializeContext()
		win32.CoUninitialize()
	}

	if cache, err := os.UserCacheDir(); err == nil {
		dir := filepath.Join(cache, "PxLocal", "WebView2")
		if err := os.MkdirAll(dir, 0700); err == nil {
			d.createWebView(dir)
			return
		}
	}
	d.createTemporaryWebView()
}

func (d *desktop) createTemporaryWebView() {
	dir, err := os.MkdirTemp("", "PxLocal-WebView2-")
	if err != nil {
		d.webViewFailed("无法创建 WebView2 临时目录")
		return
	}
	d.view.tempDir = dir
	d.createWebView(dir)
}

func (d *desktop) createWebView(dir string) {
	handler := &webViewEnvironment{desktop: d, temporary: dir == d.view.tempDir}
	err := webviewloader.CreateCoreWebView2EnvironmentWithOptions(handler,
		webviewloader.WithUserDataFolder(dir),
		webviewloader.WithAdditionalBrowserArguments("--no-proxy-server"),
	)
	if err != nil {
		handler.failed("无法启动 WebView2 环境")
	}
}

type webViewEnvironment struct {
	desktop   *desktop
	temporary bool
}

func (e *webViewEnvironment) failed(reason string) {
	if e.desktop.ctx.Err() != nil {
		return
	}
	if !e.temporary {
		e.desktop.createTemporaryWebView()
		return
	}
	e.desktop.webViewFailed(reason)
}

func (e *webViewEnvironment) EnvironmentCompleted(code webviewloader.HRESULT, env *webviewloader.ICoreWebView2Environment) webviewloader.HRESULT {
	d := e.desktop
	if d.ctx.Err() != nil {
		return 0
	}
	if code < 0 || env == nil {
		e.failed(fmt.Sprintf("创建 WebView2 环境失败 (0x%08x)", uint32(code)))
		return 0
	}
	// The loader's IUnknown pointer has already been queried for the WebView2 environment interface.
	environment := (*wv2.ICoreWebView2Environment)(unsafe.Pointer(env))
	handler := wv2.NewICoreWebView2CreateCoreWebView2ControllerCompletedHandlerByFunc(e.controllerCreated, false)
	defer handler.Release()
	if hr := environment.CreateCoreWebView2Controller(win32.HWND(d.hwnd), handler); hr.FAILED() {
		e.failed(fmt.Sprintf("启动 WebView2 控件失败 (0x%08x)", uint32(hr)))
	}
	return 0
}

func (e *webViewEnvironment) controllerCreated(code com.Error, controller *wv2.ICoreWebView2Controller) com.Error {
	d := e.desktop
	if d.ctx.Err() != nil {
		if controller != nil {
			controller.Close()
		}
		return com.OK
	}
	if code.FAILED() || controller == nil {
		e.failed(fmt.Sprintf("创建 WebView2 控件失败 (0x%08x)", uint32(code)))
		return com.OK
	}
	controller.AddRef()
	d.view.controller = controller
	if err := d.configureWebView(); err != nil {
		d.webViewFailed("无法配置 WebView2 控制页")
	}
	return com.OK
}

func (d *desktop) configureWebView() error {
	defer com.NewScope().Leave()
	var view *wv2.ICoreWebView2
	if hr := d.view.controller.GetCoreWebView2(&view); hr.FAILED() {
		return hr
	}
	defer view.Release()
	var settings *wv2.ICoreWebView2Settings
	if hr := view.GetSettings(&settings); hr.FAILED() {
		return hr
	}
	defer settings.Release()
	settings.SetAreHostObjectsAllowed(0)
	settings.SetAreDevToolsEnabled(0)
	settings.SetIsStatusBarEnabled(0)
	var settings4 *wv2.ICoreWebView2Settings4
	if hr := settings.QueryInterface(&wv2.IID_ICoreWebView2Settings4, unsafe.Pointer(&settings4)); win32.SUCCEEDED(hr) {
		defer settings4.Release()
		settings4.SetAreBrowserAcceleratorKeysEnabled(0)
		settings4.SetIsPasswordAutosaveEnabled(0)
		settings4.SetIsGeneralAutofillEnabled(0)
	}
	if err := d.bindWebViewEvents(view); err != nil {
		return err
	}

	d.view.resize(d.hwnd)
	return com.NewErrorOrNil(view.Navigate(d.url).HRESULT())
}

func (d *desktop) bindWebViewEvents(view *wv2.ICoreWebView2) error {
	page, _, _ := strings.Cut(d.url, "#")
	var token wv2.EventRegistrationToken
	navigation := wv2.NewICoreWebView2NavigationStartingEventHandlerByFunc(func(_ *wv2.ICoreWebView2, args *wv2.ICoreWebView2NavigationStartingEventArgs) com.Error {
		var raw win32.PWSTR
		hr := args.GetUri(&raw)
		uri := takeWebViewString(raw)
		// Only the UI itself and same-origin Blob downloads generated by the rule editor belong here.
		if hr.FAILED() || (uri != d.url && uri != page && !strings.HasPrefix(uri, "blob:"+page)) {
			return args.SetCancel(1)
		}
		return com.OK
	}, true)
	if hr := view.Add_NavigationStarting(navigation, &token); hr.FAILED() {
		return hr
	}
	popups := wv2.NewICoreWebView2NewWindowRequestedEventHandlerByFunc(func(_ *wv2.ICoreWebView2, args *wv2.ICoreWebView2NewWindowRequestedEventArgs) com.Error {
		return args.SetHandled(1)
	}, true)
	if hr := view.Add_NewWindowRequested(popups, &token); hr.FAILED() {
		return hr
	}

	onMessage := wv2.NewICoreWebView2WebMessageReceivedEventHandlerByFunc(func(_ *wv2.ICoreWebView2, args *wv2.ICoreWebView2WebMessageReceivedEventArgs) com.Error {
		var raw win32.PWSTR
		hr := args.GetSource(&raw)
		if source := takeWebViewString(raw); hr.FAILED() || (source != page && source != d.url) {
			return com.OK
		}
		raw = nil
		hr = args.TryGetWebMessageAsString(&raw)
		if theme := takeWebViewString(raw); !hr.FAILED() && (theme == "light" || theme == "dark") {
			setTitleBarTheme(d.hwnd, theme == "dark")
		}
		return com.OK
	}, true)
	if hr := view.Add_WebMessageReceived(onMessage, &token); hr.FAILED() {
		return hr
	}

	// If the initial UI never loads, keep the tray accessible and try the same URL in the browser.
	completed := wv2.NewICoreWebView2NavigationCompletedEventHandlerByFunc(func(view *wv2.ICoreWebView2, args *wv2.ICoreWebView2NavigationCompletedEventArgs) com.Error {
		if !d.view.pageReady {
			var success int32
			if hr := args.GetIsSuccess(&success); hr.FAILED() || success == 0 {
				d.webViewFailed("WebView2 无法加载本地控制页")
			} else {
				d.view.pageReady = true
				d.sendNodeSearch(view)
			}
		}
		return com.OK
	}, true)
	return com.NewErrorOrNil(view.Add_NavigationCompleted(completed, &token).HRESULT())
}

func takeWebViewString(raw win32.PWSTR) string {
	if raw == nil {
		return ""
	}
	defer win32.CoTaskMemFree(unsafe.Pointer(raw))
	return win32.PwstrToStr(raw)
}

func (d *desktop) webViewFailed(reason string) {
	if d.view.failed {
		return
	}
	d.app.logs.add("INFO", "", reason+"，已回退至系统浏览器")
	// Tear down the controller after returning from the WebView2 callback.
	user32.NewProc("PostMessageW").Call(d.hwnd, webViewErrorMessage, 0, 0)
}

func (v *desktopWebView) resize(hwnd uintptr) {
	if v.controller == nil {
		return
	}
	var client win32.RECT
	win32.GetClientRect(win32.HWND(hwnd), &client)
	v.controller.SetBounds(wv2.TagRECT(client))
	visible, _, _ := user32.NewProc("IsWindowVisible").Call(hwnd)
	minimized, _, _ := user32.NewProc("IsIconic").Call(hwnd)
	var show int32
	if visible != 0 && minimized == 0 {
		show = 1
	}
	v.controller.SetIsVisible(show)
}

func (v *desktopWebView) close() {
	if v.controller != nil {
		controller := v.controller
		v.controller = nil
		controller.Close()
		controller.Release()
	}
	if v.cleanupCOM != nil {
		v.cleanupCOM()
		v.cleanupCOM = nil
	}
	if v.tempDir != "" {
		_ = os.RemoveAll(v.tempDir)
		v.tempDir = ""
	}
}
