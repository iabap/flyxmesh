//go:build !windows

package main

func (*app) reloadHotkeys(HotkeySettings, bool) error { return nil }
