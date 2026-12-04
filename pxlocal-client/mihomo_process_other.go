//go:build !windows

package main

import (
	"os/exec"
	"sync"
)

func startMihomoProcess(exe, home, config string) (*mihomoProcess, error) {
	cmd := exec.Command(exe, "-d", home, "-f", config)
	cmd.Dir = home
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	process := &mihomoProcess{done: make(chan struct{})}
	go func() {
		_ = cmd.Wait()
		close(process.done)
	}()
	var stopOnce sync.Once
	process.stop = func() {
		stopOnce.Do(func() {
			_ = cmd.Process.Kill()
		})
		<-process.done
	}
	return process, nil
}
