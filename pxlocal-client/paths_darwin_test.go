//go:build darwin && cgo

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

func TestMacBundleMoveKeepsDataAndFindsBundledCores(t *testing.T) {
	if action := os.Getenv("FLYX_TEST_MOVE_BUNDLE"); action == "1" {
		testMacBundleMove(t)
		return
	}

	dir := t.TempDir()
	bundle := filepath.Join(dir, "Before", "FlyxMesh.app", "Contents", "MacOS")
	cores := filepath.Join(bundle, "cores")
	if err := os.MkdirAll(cores, 0700); err != nil {
		t.Fatal(err)
	}
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	binary, err := os.ReadFile(exe)
	if err != nil {
		t.Fatal(err)
	}
	child := filepath.Join(bundle, "FlyxMesh")
	if err := os.WriteFile(child, binary, 0700); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"mihomo", "geosite.dat"} {
		if err := os.WriteFile(filepath.Join(cores, name), []byte("fixture"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	cmd := exec.CommandContext(t.Context(), child, "-test.run=^TestMacBundleMoveKeepsDataAndFindsBundledCores$")
	cmd.Env = append(os.Environ(), "FLYX_TEST_MOVE_BUNDLE=1", "HOME="+dir)
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("bundle move failed: %v\n%s", err, output)
	}
}

func testMacBundleMove(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	oldDir := filepath.Dir(exe)
	oldConfig := filepath.Join(oldDir, "pxlocal.json")
	cfg := defaults()
	cfg.HTTPPort = 57890
	if err := writeJSON(oldConfig, cfg); err != nil {
		t.Fatal(err)
	}

	dataDir, err := clientDataDir(exe)
	if err != nil {
		t.Fatal(err)
	}
	a := &app{path: filepath.Join(dataDir, "pxlocal.json"), platform: platform{exe: exe}}
	profile := a.cachePath("feed", "version", ".yaml")
	legacyProfiles := filepath.Join(oldDir, "runtime", "profiles")
	if err := os.MkdirAll(legacyProfiles, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(legacyProfiles, filepath.Base(profile)), []byte("offline"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := migrateClientData(exe, dataDir); err != nil {
		t.Fatal(err)
	}

	bundle, err := currentAppBundle(exe)
	if err != nil {
		t.Fatal(err)
	}
	moved := filepath.Join(filepath.Dir(filepath.Dir(bundle)), "Moved.app")
	if err := os.Rename(bundle, moved); err != nil {
		t.Fatal(err)
	}
	core, err := a.coreBinary("mihomo")
	if want := filepath.Join(moved, "Contents", "MacOS", "cores", "mihomo"); err != nil || core != want {
		t.Fatalf("core path = %q, %v; want %q", core, err, want)
	}
	if _, geosite, _ := a.xrayAssets(); !geosite {
		t.Fatal("moved Xray data unavailable")
	}
	if saved, err := loadConfig(a.path); err != nil || saved.HTTPPort != cfg.HTTPPort {
		t.Fatalf("migrated config lost: port %d, %v", saved.HTTPPort, err)
	}
	if body, err := os.ReadFile(profile); err != nil || string(body) != "offline" {
		t.Fatalf("migrated offline subscription lost: %q, %v", body, err)
	}
	if _, err := os.Stat(oldDir); !os.IsNotExist(err) {
		t.Fatalf("original bundle directory was recreated: %v", err)
	}
}
