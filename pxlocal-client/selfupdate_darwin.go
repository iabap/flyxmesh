//go:build darwin

package main

import (
	"context"
	_ "embed"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
)

func selfUpdateSupported() bool { return true }

func currentAppBundle(exe string) (string, error) {
	resolved, err := filepath.EvalSymlinks(exe)
	if err == nil && resolved != "" {
		exe = resolved
	}
	dir := filepath.Dir(exe)
	for range 6 {
		if strings.HasSuffix(strings.ToLower(dir), ".app") {
			return dir, nil
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			break
		}
		dir = parent
	}
	return "", errors.New("当前并非从 FlyxMesh.app 运行，请手动下载更新")
}

//go:embed updater/apply_macos.sh
var macUpdateScript []byte

func prepareUpdateSwap(ctx context.Context, extracted, currentExe, version string) (string, error) {
	if currentExe == "" {
		return "", errors.New("无法定位当前应用路径")
	}
	target, err := currentAppBundle(liveExecutablePath(currentExe))
	if err != nil {
		return "", err
	}
	staged := filepath.Join(extracted, "FlyxMesh.app")
	manifest := filepath.Join(staged, "Contents", "Info.plist")
	parts := parseReleaseVersion(version)
	if parts == nil {
		return "", errChangedPackage
	}
	// The bundle's short version is the three numeric components of the release tag.
	for key, expected := range map[string]string{
		"CFBundleIdentifier":         "io.flyxmesh.client",
		"CFBundleExecutable":         "FlyxMesh",
		"CFBundleShortVersionString": strings.Join(parts[1:4], "."),
	} {
		value, err := exec.CommandContext(ctx, "/usr/bin/plutil", "-extract", key, "raw", "-o", "-", manifest).Output()
		if err != nil || strings.TrimSpace(string(value)) != expected {
			return "", errors.New("更新包的应用标识或版本与发布信息不符，请重新检查更新")
		}
	}
	parent := filepath.Dir(target)
	work, err := os.MkdirTemp(parent, ".flyx-install-*")
	if err != nil {
		return "", errors.New("当前应用目录没有写入权限，请将 FlyxMesh.app 移至可写目录或手动下载更新")
	}
	if err := exec.CommandContext(ctx, "/usr/bin/ditto", staged, filepath.Join(work, "next.app")).Run(); err != nil {
		_ = os.RemoveAll(work)
		return "", errors.New("无法暂存更新，请检查应用目录的权限和剩余空间")
	}
	return work, nil
}

func installStagedUpdate(stageDir, work, currentExe string) error {
	targetApp, err := currentAppBundle(liveExecutablePath(currentExe))
	if err != nil {
		return err
	}
	if filepath.Dir(targetApp) != filepath.Dir(work) {
		return errors.New("应用位置已变化，请重新检查更新")
	}
	scriptPath := filepath.Join(stageDir, "apply-update.sh")
	if err := os.WriteFile(scriptPath, macUpdateScript, 0700); err != nil {
		return errors.New("无法准备更新脚本")
	}
	cmd := exec.Command("/bin/sh", scriptPath, strconv.Itoa(os.Getpid()), work, targetApp, stageDir)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("无法启动更新程序: %w", err)
	}
	return nil
}
