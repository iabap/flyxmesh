//go:build !windows && !darwin

package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"syscall"
)

type platform struct {
	exe, backupPath string
}

const (
	windowsIntegration   = false
	systemProxySupported = false
	browserCommand       = "xdg-open"
)

func isElevated() bool { return os.Geteuid() == 0 }

func relaunchElevated() error { return errors.New("管理员提权重启仅支持 Windows") }

func (platform) apply(_ Settings, _ string) error { return nil }
func (platform) autoStart(enabled bool) error {
	if enabled {
		return errors.New("开机自启仅支持 Windows")
	}
	return nil
}

func lockInstance(dir string, _, _ bool) (func(), error) {
	f, err := os.OpenFile(filepath.Join(dir, ".pxlocal.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		f.Close()
		return nil, fmt.Errorf("无法锁定程序目录，%s 可能已运行: %w", appName, err)
	}
	return func() { _ = f.Close() }, nil
}

func runDesktop(ctx context.Context, _ *app, url string, minimized bool, _ func()) error {
	if !minimized {
		openBrowser(url)
	}
	<-ctx.Done()
	return nil
}
