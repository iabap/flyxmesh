package main

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestUpdateResultIsVersionOnlyAndConsumedOnce(t *testing.T) {
	original := appVersion
	t.Cleanup(func() { appVersion = original })
	dir := t.TempDir()
	a := &app{path: filepath.Join(dir, "pxlocal.json")}
	path := filepath.Join(dir, ".flyx-update-pending")
	appVersion = "v1.0.0"
	forget := a.rememberUpdate("v1.0.1")
	body, err := os.ReadFile(path)
	if err != nil || string(body) != updateReceiptPrefix+"v1.0.1" {
		t.Fatalf("receipt %q %v", body, err)
	}
	forget()
	a.readUpdateResult()
	if a.selfUpdateSnapshot().Phase != "idle" {
		t.Fatal("failed staging should not be reported as a restart")
	}
	a.rememberUpdate("v1.0.1")
	a.readUpdateResult()
	if result := a.selfUpdateSnapshot(); result.Phase != "interrupted" || !result.Recheck {
		t.Fatalf("missed rollback: %+v", result)
	}
	current := &app{path: a.path}
	current.readUpdateResult()
	if current.selfUpdateSnapshot().Phase != "idle" {
		t.Fatal("a previous receipt was reported twice")
	}
	appVersion = "1.0.1"
	current.rememberUpdate("v1.0.1")
	current.readUpdateResult()
	if result := current.selfUpdateSnapshot(); result.Phase != "updated" || result.Version != appVersion {
		t.Fatalf("did not recognize successful installation: %+v", result)
	}
	old := &app{path: a.path}
	old.rememberUpdate("v1.0.1")
	when := time.Now().Add(-25 * time.Hour)
	if err := os.Chtimes(path, when, when); err != nil {
		t.Fatal(err)
	}
	old.readUpdateResult()
	if old.selfUpdateSnapshot().Phase != "idle" {
		t.Fatal("stale receipt resurfaced")
	}
}

func TestUpdateStagesOnlyDistributableWindowsFiles(t *testing.T) {
	root, installed := t.TempDir(), t.TempDir()
	exe := filepath.Join(installed, "我的 FlyxMesh.exe")
	save := func(path, body string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(body), 0600); err != nil {
			t.Fatal(err)
		}
	}
	for _, relative := range desktopPayloadFiles(true, true) {
		save(filepath.Join(root, relative), "new")
	}
	save(exe, "old")
	save(filepath.Join(root, "使用说明.txt"), "docs")
	custom := []string{"pxlocal.json", "proxy-backup.json", "runtime/profiles/feed", "cores/kept.dat"}
	for _, path := range custom {
		save(filepath.Join(installed, path), "keep")
		save(filepath.Join(root, path), "ignored")
	}
	if err := validateDesktopPayload(t.Context(), root, "windows", "amd64", "full"); err == nil {
		t.Fatal("invalid executables accepted")
	}
	work, err := prepareWindowsFiles(t.Context(), root, exe, true)
	if err != nil {
		t.Fatal(err)
	}
	for _, relative := range custom {
		if _, err := os.Stat(filepath.Join(work, "new", relative)); !os.IsNotExist(err) {
			t.Errorf("unmanaged file %s staged", relative)
		}
		if body, err := os.ReadFile(filepath.Join(installed, relative)); err != nil || string(body) != "keep" {
			t.Errorf("user file %s was modified", relative)
		}
	}
	for _, relative := range []string{filepath.Base(exe), "cores/mihomo.exe", "cores/geoip.dat", "使用说明.txt"} {
		if _, err := os.Stat(filepath.Join(work, "new", relative)); err != nil {
			t.Error(err)
		}
	}
	if body, err := os.ReadFile(exe); err != nil || string(body) != "old" {
		t.Fatal("staging replaced the running executable")
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := prepareWindowsFiles(ctx, root, exe, true); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancellation ignored: %v", err)
	}
	if err := os.Mkdir(filepath.Join(installed, "cores", "mihomo.exe"), 0700); err != nil {
		t.Fatal(err)
	}
	if _, err := prepareWindowsFiles(t.Context(), root, exe, true); err == nil {
		t.Fatal("directory in place of an executable was not caught")
	}
	dirs, _ := filepath.Glob(filepath.Join(installed, ".flyx-install-*"))
	if len(dirs) != 1 || dirs[0] != work {
		t.Fatal("cancelled staging left temporary files")
	}
}
