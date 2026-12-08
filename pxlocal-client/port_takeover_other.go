//go:build !darwin || !cgo

package main

func takeOverProxyPort(_ int) (string, error) { return "", nil }
