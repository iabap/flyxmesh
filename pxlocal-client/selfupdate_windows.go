//go:build windows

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

func findStagedWindowsRoot(extractDir string) (string, error) {
	var found string
	err := filepath.WalkDir(extractDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return nil
		}
		if strings.EqualFold(d.Name(), "FlyxMesh.exe") {
			found = filepath.Dir(path)
			return fs.SkipAll
		}
		return nil
	})
	if err != nil || found == "" {
		return "", errors.New("更新包中未找到 FlyxMesh.exe")
	}
	return found, nil
}

func installStagedUpdate(stageDir, extractDir, currentExe string) error {
	if currentExe == "" {
		return errors.New("无法定位当前程序路径")
	}
	sourceDir, err := findStagedWindowsRoot(extractDir)
	if err != nil {
		return err
	}
	targetDir := filepath.Dir(currentExe)
	exeName := filepath.Base(currentExe)

	// Verify write permission before shutting down the running instance.
	probeFile := filepath.Join(targetDir, fmt.Sprintf(".flyx-update-probe-%d", os.Getpid()))
	if err := os.WriteFile(probeFile, []byte("ok"), 0600); err != nil {
		return errors.New("当前程序目录没有写入权限，请以管理员身份运行或手动下载更新")
	}
	_ = os.Remove(probeFile)

	scriptPath := filepath.Join(stageDir, "apply-update.ps1")
	script := `param(
  [int]$OldPid,
  [string]$SourceDir,
  [string]$TargetDir,
  [string]$ExeName,
  [string]$StageDir
)
$ErrorActionPreference = 'Stop'
for ($i = 0; $i -lt 120; $i++) {
  if (-not (Get-Process -Id $OldPid -ErrorAction SilentlyContinue)) { break }
  Start-Sleep -Milliseconds 250
}
Start-Sleep -Milliseconds 300
$preserve = @('pxlocal.json', 'proxy-backup.json', 'runtime')
Get-ChildItem -LiteralPath $SourceDir -Force | ForEach-Object {
  if ($preserve -contains $_.Name.ToLowerInvariant()) { return }
  $dest = Join-Path $TargetDir $_.Name
  for ($attempt = 0; $attempt -lt 20; $attempt++) {
    try {
      if ($_.PSIsContainer) {
        if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
        Copy-Item -LiteralPath $_.FullName -Destination $dest -Recurse -Force
      } else {
        Copy-Item -LiteralPath $_.FullName -Destination $dest -Force
      }
      break
    } catch {
      if ($attempt -eq 19) { throw }
      Start-Sleep -Milliseconds 300
    }
  }
}
$targetExe = Join-Path $TargetDir $ExeName
Start-Process -FilePath $targetExe -ArgumentList '--wait-restart' -WorkingDirectory $TargetDir
Start-Sleep -Seconds 2
Remove-Item -LiteralPath $StageDir -Recurse -Force -ErrorAction SilentlyContinue
`
	if err := os.WriteFile(scriptPath, []byte(script), 0600); err != nil {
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
		"-SourceDir", sourceDir,
		"-TargetDir", targetDir,
		"-ExeName", exeName,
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
