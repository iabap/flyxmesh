//go:build darwin

package main

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
)

func clientDataDir(exe string) (string, error) {
	if _, err := currentAppBundle(exe); err != nil {
		return filepath.Dir(exe), nil
	}
	base, err := os.UserConfigDir()
	if err != nil {
		return "", err
	}
	dir := filepath.Join(base, appName)
	return dir, os.MkdirAll(dir, 0700)
}

// Run under the instance lock. Copy the config last so an interrupted
// migration can retry, and leave the legacy data available for rollback.
func migrateClientData(exe, dir string) error {
	legacy := filepath.Dir(exe)
	if legacy == dir {
		return nil
	}
	config := filepath.Join(dir, "pxlocal.json")
	if _, err := os.Lstat(config); !errors.Is(err, os.ErrNotExist) {
		return err
	}
	oldConfig := filepath.Join(legacy, "pxlocal.json")
	data, err := os.ReadFile(oldConfig)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}

	// The offline subscription files are the durable part of runtime. The
	// per-core runtime configurations are regenerated on startup.
	profiles := filepath.Join(legacy, "runtime", "profiles")
	entries, err := os.ReadDir(profiles)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if len(entries) > 0 {
		target := filepath.Join(dir, "runtime", "profiles")
		if err := os.MkdirAll(target, 0700); err != nil {
			return err
		}
		for _, entry := range entries {
			if !entry.Type().IsRegular() || strings.HasPrefix(entry.Name(), ".") {
				continue
			}
			if err := copyLegacyData(profiles, target, entry.Name()); err != nil {
				return err
			}
		}
	}
	if err := copyLegacyData(legacy, dir, "proxy-backup.json"); err != nil {
		return err
	}
	return writeFile(config, data)
}

func copyLegacyData(source, dest, name string) error {
	from, to := filepath.Join(source, name), filepath.Join(dest, name)
	info, err := os.Lstat(from)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return &os.PathError{Op: "copy", Path: from, Err: fs.ErrInvalid}
	}
	if _, err := os.Lstat(to); !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	data, err := os.ReadFile(from)
	if err != nil {
		return err
	}
	return writeFile(to, data)
}
