//go:build !darwin || !cgo

package main

func liveExecutablePath(path string) string { return path }
