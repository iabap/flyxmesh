//go:build !darwin

package main

import "path/filepath"

func clientDataDir(exe string) (string, error) { return filepath.Dir(exe), nil }

func migrateClientData(_, _ string) error { return nil }
