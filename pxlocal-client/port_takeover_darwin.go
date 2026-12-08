//go:build darwin && cgo

package main

import (
	"bufio"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"time"

	"golang.org/x/sys/unix"
)

func takeOverProxyPort(port int) (string, error) {
	pid := clashPartyPID()
	if pid <= 1 {
		return "", nil
	}
	launcher := darwinProcessPath(pid)
	bundle, err := currentAppBundle(launcher)
	if err != nil || launcher != filepath.Join(bundle, "Contents", "MacOS", "Clash Party") {
		return "", nil
	}
	socket := fmt.Sprintf("/tmp/mihomo-party-%d-%d.sock", os.Getuid(), pid)
	conn, err := net.DialTimeout("unix", socket, time.Second)
	if err != nil {
		return "", nil
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(2 * time.Second)); err != nil {
		return "", nil
	}
	owner, err := unixPeerPID(conn.(*net.UnixConn))
	core := filepath.Join(bundle, "Contents", "Resources", "sidecar", "mihomo")
	if err != nil || owner <= 1 || darwinProcessPath(owner) != core {
		return "", nil
	}
	process, err := unix.SysctlKinfoProc("kern.proc.pid", owner)
	if err != nil || int(process.Eproc.Ppid) != pid || !clashPartyUsesPort(conn, port) {
		return "", nil
	}
	_ = conn.Close()

	if !quitClashParty(pid, bundle) {
		return "", errors.New("未能退出 Clash Party")
	}
	deadline := time.Now().Add(8 * time.Second)
	for darwinProcessPath(owner) == core || darwinProcessPath(pid) == launcher {
		if time.Now().After(deadline) {
			return "", errors.New("等待 Clash Party 释放代理端口超时")
		}
		time.Sleep(100 * time.Millisecond)
	}
	return "Clash Party", nil
}

// The controller's peer PID is available even if Clash Party's core runs as
// root and the kernel hides its listening sockets from this process.
func unixPeerPID(conn *net.UnixConn) (int, error) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return 0, err
	}
	var pid int
	var sockErr error
	if err := raw.Control(func(fd uintptr) {
		pid, sockErr = unix.GetsockoptInt(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERPID)
	}); err != nil {
		return 0, err
	}
	return pid, sockErr
}

func clashPartyUsesPort(conn net.Conn, port int) bool {
	req, err := http.NewRequest(http.MethodGet, "http://localhost/configs", nil)
	if err != nil {
		return false
	}
	if err := req.Write(conn); err != nil {
		return false
	}
	res, err := http.ReadResponse(bufio.NewReader(conn), req)
	if err != nil {
		return false
	}
	defer res.Body.Close()
	var cfg struct {
		HTTP  int `json:"port"`
		SOCKS int `json:"socks-port"`
		Mixed int `json:"mixed-port"`
	}
	return res.StatusCode == http.StatusOK && readJSONLimit(res.Body, &cfg, maxJSON) == nil &&
		(port == cfg.HTTP || port == cfg.SOCKS || port == cfg.Mixed)
}
