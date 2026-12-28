//go:build windows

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
	"syscall"
)

func selfUpdateSupported() bool { return true }

//go:embed updater/apply_windows.ps1
var windowsUpdateScript []byte

func prepareUpdateSwap(ctx context.Context, extracted, currentExe, _ string) (string, error) {
	return prepareWindowsFiles(ctx, extracted, currentExe, appVariant != "https-only")
}

func installStagedUpdate(stageDir, work, currentExe string) error {
	scriptPath := filepath.Join(stageDir, "apply-update.ps1")
	if err := os.WriteFile(scriptPath, windowsUpdateScript, 0600); err != nil {
		return errors.New("无法准备更新脚本")
	}

	cmd := exec.Command(
		"powershell.exe",
		"-NoProfile",
		"-NonInteractive",
		"-ExecutionPolicy", "Bypass",
		"-WindowStyle", "Hidden",
		"-File", scriptPath,
		"-OldPid", strconv.Itoa(os.Getpid()),
		"-WorkDir", work,
		"-TargetDir", filepath.Dir(currentExe),
		"-ExeName", filepath.Base(currentExe),
		"-StageDir", stageDir,
	)
	cmd.SysProcAttr = &syscall.SysProcAttr{
		HideWindow:    true,
		CreationFlags: 0x08000000 | 0x00000200, // CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP
	}
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("无法启动更新程序: %w", err)
	}
	return nil
}
