package main

import (
	"os"
	"path/filepath"
	"strings"
	"time"
)

const updateReceiptPrefix = "FlyxMesh update 1\n"

// A restart changes the control server's port. Persist only the expected
// version, never a download address, and consume it on the next launch.
func (a *app) rememberUpdate(version string) func() {
	noop := func() {}
	if a.path == "" || parseReleaseVersion(version) == nil {
		return noop
	}
	name := filepath.Join(filepath.Dir(a.path), ".flyx-update-pending")
	file, err := os.OpenFile(name, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return noop
	}
	forget := func() { _ = os.Remove(name) }
	_, err = file.WriteString(updateReceiptPrefix + version)
	if closeErr := file.Close(); err != nil || closeErr != nil {
		forget()
		return noop
	}
	return forget
}

func (a *app) readUpdateResult() {
	if a.path == "" {
		return
	}
	name := filepath.Join(filepath.Dir(a.path), ".flyx-update-pending")
	info, err := os.Lstat(name)
	if err != nil || !info.Mode().IsRegular() || info.Size() > 256 {
		return
	}
	body, err := os.ReadFile(name)
	expected, ok := strings.CutPrefix(string(body), updateReceiptPrefix)
	if err != nil || !ok {
		return
	}
	_ = os.Remove(name)
	if time.Since(info.ModTime()) > 24*time.Hour || parseReleaseVersion(expected) == nil || parseReleaseVersion(appVersion) == nil {
		return
	}
	if compareVersion(appVersion, expected) < 0 {
		a.updateState = selfUpdateStatus{Phase: "interrupted", Version: expected, Recheck: true,
			Error: "当前仍在运行 " + appVersion + "，请重新检查更新或从发布页下载。"}
		a.logs.add("ERROR", "", "上次更新未完成，"+a.updateState.Error)
	} else {
		a.updateState = selfUpdateStatus{Phase: "updated", Version: appVersion}
		a.logs.add("INFO", "", "客户端已更新至 "+appVersion)
	}
}
