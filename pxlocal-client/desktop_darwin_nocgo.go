//go:build darwin && !cgo

package main

import "context"

func runDesktop(ctx context.Context, _ *app, url string, minimized bool, _ func()) error {
	if !minimized {
		openBrowser(url)
	}
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-darwinReopen:
			openBrowser(url)
		}
	}
}
