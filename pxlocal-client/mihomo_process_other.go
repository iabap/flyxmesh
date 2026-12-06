//go:build !windows

package main

import (
	"os/exec"
	"sync"
)

func startCoreProcessWithEnv(exe, home string, env []string, args ...string) (*mihomoProcess, error) {
	cmd := exec.Command(exe, args...)
	cmd.Dir = home
	if len(env) != 0 {
		cmd.Env = append(cmd.Environ(), env...)
	}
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

func hideWindow(*exec.Cmd) {}
