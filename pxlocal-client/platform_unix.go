//go:build !windows

package main

import (
	"fmt"
	"os"
	"os/exec"
)

func openBrowser(url string) {
	go func() {
		if err := exec.Command(browserCommand, url).Run(); err != nil {
			fmt.Fprintln(os.Stderr, url)
		}
	}()
}

func reportError(message string) { fmt.Fprintln(os.Stderr, message) }
