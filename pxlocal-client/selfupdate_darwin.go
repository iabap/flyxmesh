//go:build darwin

package main

import (
	"errors"
	"fmt"
	"io/fs"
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

func findStagedAppBundle(extractDir string) (string, error) {
	var found string
	err := filepath.WalkDir(extractDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil || !d.IsDir() {
			return nil
		}
		if strings.HasSuffix(strings.ToLower(d.Name()), ".app") {
			found = path
			return fs.SkipAll
		}
		return nil
	})
	if err != nil || found == "" {
		return "", errors.New("更新包中未找到 FlyxMesh.app")
	}
	return found, nil
}

func installStagedUpdate(stageDir, extractDir, currentExe string) error {
	if currentExe == "" {
		return errors.New("无法定位当前应用路径")
	}
	targetApp, err := currentAppBundle(liveExecutablePath(currentExe))
	if err != nil {
		return err
	}
	stagedApp, err := findStagedAppBundle(extractDir)
	if err != nil {
		return err
	}
	parentDir := filepath.Dir(targetApp)
	probeFile := filepath.Join(parentDir, fmt.Sprintf(".flyx-update-probe-%d", os.Getpid()))
	if err := os.WriteFile(probeFile, []byte("ok"), 0600); err != nil {
		return errors.New("当前应用目录没有写入权限，请将 FlyxMesh.app 移至可写目录或手动下载更新")
	}
	_ = os.Remove(probeFile)

	scriptPath := filepath.Join(stageDir, "apply-update.sh")
	script := `#!/bin/sh
set -eu
OLD_PID="$1"
STAGED_APP="$2"
TARGET_APP="$3"
STAGE_DIR="$4"

i=0
while [ "$i" -lt 120 ]; do
  if ! kill -0 "$OLD_PID" 2>/dev/null; then
    break
  fi
  sleep 0.25
  i=$((i + 1))
done
sleep 0.3

BACKUP_APP="${TARGET_APP}.flyx-old.$$"
mv "$TARGET_APP" "$BACKUP_APP"
if ! mv "$STAGED_APP" "$TARGET_APP"; then
  mv "$BACKUP_APP" "$TARGET_APP" 2>/dev/null || true
  exit 1
fi
rm -rf "$BACKUP_APP" 2>/dev/null || true
xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
open -n "$TARGET_APP" >/dev/null 2>&1 || true
rm -rf "$STAGE_DIR" 2>/dev/null || true
`
	if err := os.WriteFile(scriptPath, []byte(script), 0700); err != nil {
		return errors.New("无法准备更新脚本")
	}
	cmd := exec.Command("/bin/sh", scriptPath, strconv.Itoa(os.Getpid()), stagedApp, targetApp, stageDir)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("无法启动更新程序: %w", err)
	}
	return nil
}
