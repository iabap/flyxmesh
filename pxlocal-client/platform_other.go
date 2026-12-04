//go:build !windows

package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"syscall"
)

type platform struct {
	exe, backupPath string
}

const windowsIntegration = false

func lockInstance(dir string, _ bool) (func(), error) {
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

func (platform) apply(_ Settings, _ string) error { return nil }
func (platform) autoStart(enabled bool) error {
	if enabled {
		return errors.New("开机自启仅支持 Windows")
	}
	return nil
}

func runDesktop(ctx context.Context, _ *app, url string, minimized bool, _ func()) error {
	if !minimized {
		openBrowser(url)
	}
	<-ctx.Done()
	return nil
}

func openBrowser(url string) {
	browser := "xdg-open"
	if runtime.GOOS == "darwin" {
		browser = "open"
	}
	go func() {
		if err := exec.Command(browser, url).Run(); err != nil {
			fmt.Fprintln(os.Stderr, url)
		}
	}()
}

func reportError(message string) { fmt.Fprintln(os.Stderr, message) }
