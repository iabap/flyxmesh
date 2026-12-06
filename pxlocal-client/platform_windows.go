//go:build windows

package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

type platform struct {
	exe, backupPath string
}

const (
	windowsIntegration   = true
	systemProxySupported = true
	internetKey          = `Software\Microsoft\Windows\CurrentVersion\Internet Settings`
	environmentKey       = `Environment`
	runKey               = `Software\Microsoft\Windows\CurrentVersion\Run`
)

var (
	user32  = windows.NewLazySystemDLL("user32.dll")
	shell32 = windows.NewLazySystemDLL("shell32.dll")
	wininet = windows.NewLazySystemDLL("wininet.dll")
)

func isElevated() bool { return windows.GetCurrentProcessToken().IsElevated() }

func relaunchElevated() error {
	exe, err := os.Executable()
	if err != nil {
		return fmt.Errorf("无法定位 FlyxMesh 程序: %w", err)
	}
	action := windows.StringToUTF16Ptr("runas")
	target := windows.StringToUTF16Ptr(exe)
	args := windows.StringToUTF16Ptr("--wait-restart")
	result, _, callErr := shell32.NewProc("ShellExecuteW").Call(0,
		uintptr(unsafe.Pointer(action)), uintptr(unsafe.Pointer(target)), uintptr(unsafe.Pointer(args)), 0, 1)
	if result <= 32 {
		if errors.Is(callErr, windows.ERROR_CANCELLED) {
			return errors.New("已取消管理员权限请求，FlyxMesh 仍在运行")
		}
		return fmt.Errorf("无法以管理员身份重启 FlyxMesh（Windows 错误 %d），当前程序仍在运行", result)
	}
	return nil
}

func lockInstance(_ string, minimized, waitRestart bool) (func(), error) {
	user, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return nil, err
	}
	name := windows.StringToUTF16Ptr(`Global\PxLocal-` + user.User.Sid.String())
	deadline := time.Now().Add(10 * time.Second)
	for {
		// The handle keeps the named object alive. No ownership or write access is needed.
		handle, err := windows.CreateMutexEx(nil, name, 0, windows.SYNCHRONIZE)
		if err == nil {
			return func() { _ = windows.CloseHandle(handle) }, nil
		}
		if !errors.Is(err, windows.ERROR_ALREADY_EXISTS) {
			return nil, err
		}
		_ = windows.CloseHandle(handle)
		if remaining := time.Until(deadline); waitRestart && remaining > 0 {
			time.Sleep(min(60*time.Millisecond, remaining))
			continue
		}
		break
	}
	if minimized && !waitRestart {
		return nil, nil
	}
	// A second launch can arrive while the first is still creating its window.
	for deadline := time.Now().Add(8 * time.Second); time.Now().Before(deadline); {
		if wakeDesktop() {
			return nil, nil
		}
		time.Sleep(60 * time.Millisecond)
	}
	return nil, fmt.Errorf("%s 已运行，但无法找到其桌面窗口", appName)
}

func wakeDesktop() bool {
	class := windows.StringToUTF16Ptr(desktopClass)
	hwnd, _, _ := user32.NewProc("FindWindowW").Call(uintptr(unsafe.Pointer(class)), 0)
	if hwnd == 0 {
		return false
	}
	var pid uint32
	user32.NewProc("GetWindowThreadProcessId").Call(hwnd, uintptr(unsafe.Pointer(&pid)))
	if pid != 0 {
		user32.NewProc("AllowSetForegroundWindow").Call(uintptr(pid))
	}
	posted, _, _ := user32.NewProc("PostMessageW").Call(hwnd, showDesktopMessage, 0, 0)
	return posted != 0
}

type registryValue struct {
	Type   uint32 `json:"type"`
	Text   string `json:"text,omitempty"`
	Number uint32 `json:"number,omitempty"`
}

type registryBackup struct {
	Proxy map[string]registryValue `json:"proxy,omitempty"`
	Env   map[string]registryValue `json:"environment,omitempty"`
}

func snapshot(key string, names ...string) (map[string]registryValue, error) {
	k, _, err := registry.CreateKey(registry.CURRENT_USER, key, registry.QUERY_VALUE)
	if err != nil {
		return nil, err
	}
	defer k.Close()
	values := make(map[string]registryValue, len(names))
	for _, name := range names {
		_, kind, err := k.GetValue(name, nil)
		if errors.Is(err, registry.ErrNotExist) {
			values[name] = registryValue{}
			continue
		}
		if err != nil {
			return nil, err
		}
		value := registryValue{Type: kind}
		switch kind {
		case registry.SZ, registry.EXPAND_SZ:
			value.Text, _, err = k.GetStringValue(name)
		case registry.DWORD:
			n, _, readErr := k.GetIntegerValue(name)
			value.Number, err = uint32(n), readErr
		default:
			return nil, fmt.Errorf("注册表值 %s 的类型不受支持", name)
		}
		if err != nil {
			return nil, err
		}
		values[name] = value
	}
	return values, nil
}

func writeRegistry(key string, values map[string]registryValue) error {
	k, _, err := registry.CreateKey(registry.CURRENT_USER, key, registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer k.Close()
	var errs []error
	for name, v := range values {
		switch v.Type {
		case 0:
			if err = k.DeleteValue(name); errors.Is(err, registry.ErrNotExist) {
				err = nil
			}
		case registry.SZ:
			err = k.SetStringValue(name, v.Text)
		case registry.EXPAND_SZ:
			err = k.SetExpandStringValue(name, v.Text)
		case registry.DWORD:
			err = k.SetDWordValue(name, v.Number)
		default:
			err = fmt.Errorf("注册表值 %s 的备份类型无效", name)
		}
		errs = append(errs, err)
	}
	return errors.Join(errs...)
}

func (p platform) apply(settings Settings, address string) error {
	f, err := os.Open(p.backupPath)
	var backup registryBackup
	switch {
	case err == nil:
		err = readJSON(f, &backup)
		f.Close()
		if err != nil {
			return fmt.Errorf("无法读取代理备份: %w", err)
		}
	case !errors.Is(err, os.ErrNotExist):
		return err
	}
	changed := false
	if settings.SystemProxy && backup.Proxy == nil {
		backup.Proxy, err = snapshot(internetKey, "ProxyEnable", "ProxyServer", "ProxyOverride", "AutoConfigURL")
		if err != nil {
			return err
		}
		changed = true
	}
	if settings.EnvVars && backup.Env == nil {
		backup.Env, err = snapshot(environmentKey, "HTTP_PROXY", "HTTPS_PROXY")
		if err != nil {
			return err
		}
		changed = true
	}
	if changed {
		if err := writeJSON(p.backupPath, backup); err != nil {
			return fmt.Errorf("无法保存代理备份: %w", err)
		}
	}

	var proxyErr, envErr error
	if backup.Proxy != nil {
		if settings.SystemProxy {
			proxyErr = writeRegistry(internetKey, map[string]registryValue{
				"ProxyEnable":   {Type: registry.DWORD, Number: 1},
				"ProxyServer":   {Type: registry.SZ, Text: address},
				"ProxyOverride": {Type: registry.SZ, Text: windowsProxyOverride(settings.ProxyBypass)},
				"AutoConfigURL": {},
			})
		} else {
			proxyErr = writeRegistry(internetKey, backup.Proxy)
			if proxyErr == nil {
				backup.Proxy, changed = nil, true
			}
		}
		refresh := wininet.NewProc("InternetSetOptionW")
		refresh.Call(0, 39, 0, 0) // INTERNET_OPTION_SETTINGS_CHANGED
		refresh.Call(0, 37, 0, 0) // INTERNET_OPTION_REFRESH
	}
	if backup.Env != nil {
		if settings.EnvVars {
			value := registryValue{Type: registry.SZ, Text: "http://" + address}
			envErr = writeRegistry(environmentKey, map[string]registryValue{"HTTP_PROXY": value, "HTTPS_PROXY": value})
		} else {
			envErr = writeRegistry(environmentKey, backup.Env)
			if envErr == nil {
				backup.Env, changed = nil, true
			}
		}
		environment, _ := windows.UTF16PtrFromString("Environment")
		var result uintptr
		user32.NewProc("SendMessageTimeoutW").Call(0xffff, 0x1a, 0, uintptr(unsafe.Pointer(environment)), 2, 500, uintptr(unsafe.Pointer(&result)))
	}
	if err := errors.Join(proxyErr, envErr); err != nil {
		// Preserve the prechange snapshot for a retry.
		return fmt.Errorf("更新当前用户代理设置失败: %w", err)
	}
	if !changed {
		return nil
	}
	if backup.Proxy == nil && backup.Env == nil {
		if err := os.Remove(p.backupPath); !errors.Is(err, os.ErrNotExist) {
			return err
		}
		return nil
	}
	return writeJSON(p.backupPath, backup)
}

func (p platform) autoStart(enabled bool) error {
	key, _, err := registry.CreateKey(registry.CURRENT_USER, runKey, registry.QUERY_VALUE|registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer key.Close()
	names, err := key.ReadValueNames(-1)
	if err != nil {
		return err
	}
	// Registry value names are case-insensitive. Delete the legacy uppercase
	// entry before writing the new name so Windows records the new casing.
	preserveLegacy := false
	for _, name := range names {
		if name != "FLYXMESH" && !strings.EqualFold(name, "PxLocal") {
			continue
		}
		command, _, err := key.GetStringValue(name)
		if errors.Is(err, registry.ErrNotExist) {
			continue
		}
		if err != nil {
			return err
		}
		args, err := windows.DecomposeCommandLine(command)
		if err != nil || len(args) == 0 || !strings.EqualFold(filepath.Dir(args[0]), filepath.Dir(p.exe)) {
			preserveLegacy = preserveLegacy || name == "FLYXMESH"
			continue
		}
		if err := key.DeleteValue(name); err != nil && !errors.Is(err, registry.ErrNotExist) {
			return err
		}
	}
	if enabled {
		return key.SetStringValue(appName, `"`+p.exe+`" --minimized`)
	}
	if preserveLegacy {
		return nil
	}
	if err := key.DeleteValue(appName); err != nil && !errors.Is(err, registry.ErrNotExist) {
		return err
	}
	return nil
}

func openBrowser(url string) {
	target, _ := windows.UTF16PtrFromString(url)
	action, _ := windows.UTF16PtrFromString("open")
	shell32.NewProc("ShellExecuteW").Call(0, uintptr(unsafe.Pointer(action)), uintptr(unsafe.Pointer(target)), 0, 0, 1)
}

func reportError(message string) {
	text, _ := windows.UTF16PtrFromString(message)
	title, _ := windows.UTF16PtrFromString(appName)
	user32.NewProc("MessageBoxW").Call(0, uintptr(unsafe.Pointer(text)), uintptr(unsafe.Pointer(title)), 0x10)
}
