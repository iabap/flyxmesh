//go:build darwin

package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

type platform struct {
	exe, backupPath string
}

const (
	windowsIntegration   = false
	systemProxySupported = true
	browserCommand       = "/usr/bin/open"
)

var darwinReopen = make(chan os.Signal, 1)

func lockInstance(dir string, _, waitRestart bool) (func(), error) {
	f, err := os.OpenFile(filepath.Join(dir, ".pxlocal.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return nil, err
	}
	locked := false
	signal.Notify(darwinReopen, unix.SIGUSR1)
	defer func() {
		if !locked {
			_ = f.Close()
			signal.Stop(darwinReopen)
		}
	}()
	fd := f.Fd()
	timeout := time.Second
	if waitRestart {
		timeout = 10 * time.Second
	}
	deadline := time.Now().Add(timeout)
	for {
		record := unix.Flock_t{Type: unix.F_WRLCK}
		err := unix.FcntlFlock(fd, unix.F_SETLK, &record)
		if err == nil {
			break
		}
		if !errors.Is(err, unix.EAGAIN) && !errors.Is(err, unix.EACCES) {
			return nil, err
		}
		if !waitRestart {
			owner := unix.Flock_t{Type: unix.F_WRLCK}
			if err := unix.FcntlFlock(fd, unix.F_GETLK, &owner); err != nil {
				return nil, err
			}
			// Match the live lock owner to the recorded PID. Older clients did
			// not record a PID and cannot receive the reopen signal.
			var entry [32]byte
			n, _ := f.ReadAt(entry[:], 0)
			if owner.Pid > 0 && strings.TrimSpace(string(entry[:n])) == strconv.Itoa(int(owner.Pid)) {
				if err := unix.Kill(int(owner.Pid), unix.SIGUSR1); !errors.Is(err, unix.ESRCH) {
					return nil, nil
				}
			}
		}
		if time.Now().After(deadline) {
			if waitRestart {
				return nil, errors.New("等待旧进程退出超时")
			}
			return nil, nil
		}
		time.Sleep(25 * time.Millisecond)
	}
	if err := f.Truncate(0); err != nil {
		return nil, err
	}
	if _, err := fmt.Fprintln(f, os.Getpid()); err != nil {
		return nil, err
	}
	locked = true
	return func() {
		_ = f.Truncate(0)
		_ = f.Close()
		signal.Stop(darwinReopen)
	}, nil
}

func isElevated() bool { return os.Geteuid() == 0 }

func relaunchElevated() error {
	return errors.New("请使用终端 sudo 运行以启用 macOS TUN 模式")
}

func (platform) autoStart(enabled bool) error {
	if enabled {
		return errors.New("开机自启目前仅支持 Windows")
	}
	return nil
}

var runNetworksetup = func(args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/usr/sbin/networksetup", args...)
	cmd.Env = append(os.Environ(), "LC_ALL=C")
	output, err := cmd.CombinedOutput()
	return string(output), err
}

func networksetup(args ...string) (string, error) {
	output, err := runNetworksetup(args...)
	output = strings.TrimSpace(output)
	if err != nil {
		return "", fmt.Errorf("networksetup %s: %s: %w", args[0], output, err)
	}
	// Some networksetup errors are printed even when the exit status is zero.
	if strings.HasPrefix(output, "** Error:") || strings.HasPrefix(args[0], "-set") && output != "" {
		return "", fmt.Errorf("networksetup %s: %s", args[0], output)
	}
	return output, nil
}

func darwinNetworkServices(output string) []string {
	var names []string
	for line := range strings.SplitSeq(output, "\n") {
		name := strings.TrimSpace(line)
		if name == "" || strings.HasPrefix(name, "*") || strings.HasPrefix(name, "An asterisk (*)") {
			continue
		}
		switch strings.ToLower(name) {
		case "bluetooth pan", "bluetooth dun", "thunderbolt bridge", "iphone usb", "firewire":
			continue
		}
		names = append(names, name)
	}
	return names
}

type darwinProxy struct {
	Enabled       bool   `json:"enabled"`
	Server        string `json:"server"`
	Port          int    `json:"port"`
	Authenticated bool   `json:"authenticated"`
}

type darwinServiceProxy struct {
	Service string      `json:"service"`
	Web     darwinProxy `json:"web"`
	Secure  darwinProxy `json:"secure_web"`
	Bypass  []string    `json:"bypass"`
}

func parseDarwinProxy(output string) (darwinProxy, error) {
	values := make(map[string]string)
	for line := range strings.SplitSeq(output, "\n") {
		key, value, ok := strings.Cut(line, ":")
		if ok {
			values[key] = strings.TrimSpace(value)
		}
	}
	enabled, server := values["Enabled"], values["Server"]
	_, hasServer := values["Server"]
	port, err := strconv.Atoi(values["Port"])
	auth := values["Authenticated Proxy Enabled"]
	if !hasServer || enabled != "Yes" && enabled != "No" || err != nil || port < 0 || port > 65535 ||
		(auth != "0" && auth != "1") {
		return darwinProxy{}, errors.New("无法解析 macOS 代理设置")
	}
	return darwinProxy{Enabled: enabled == "Yes", Server: server, Port: port, Authenticated: auth == "1"}, nil
}

func darwinBypassDomains(output, service string) []string {
	if output == "" || output == "There aren't any bypass domains set on "+service+"." {
		return nil
	}
	return strings.Split(strings.ReplaceAll(output, "\r\n", "\n"), "\n")
}

func darwinProxyBypass(original []string, custom string) []string {
	seen := make(map[string]bool)
	var domains []string
	add := func(domain string) {
		key := strings.ToLower(domain)
		if !seen[key] {
			seen[key] = true
			domains = append(domains, domain)
		}
	}
	for _, domain := range original {
		add(domain)
	}
	for domain := range strings.SplitSeq(windowsProxyOverride(custom), ";") {
		switch strings.ToLower(domain) {
		case "<local>":
			add("*.local")
			add("169.254/16")
		case "127.*":
			add("127.0.0.1")
		default:
			add(domain)
		}
	}
	return domains
}

func readDarwinServiceProxy(service string) (darwinServiceProxy, error) {
	snapshot := darwinServiceProxy{Service: service}
	for i, kind := range []string{"webproxy", "securewebproxy"} {
		output, err := networksetup("-get"+kind, service)
		if err != nil {
			return darwinServiceProxy{}, err
		}
		proxy, err := parseDarwinProxy(output)
		if err != nil {
			return darwinServiceProxy{}, err
		}
		if i == 0 {
			snapshot.Web = proxy
		} else {
			snapshot.Secure = proxy
		}
	}
	output, err := networksetup("-getproxybypassdomains", service)
	snapshot.Bypass = darwinBypassDomains(output, service)
	return snapshot, err
}

func writeDarwinServiceProxy(snapshot darwinServiceProxy) error {
	var errs []error
	for i, kind := range []string{"webproxy", "securewebproxy"} {
		proxy := snapshot.Web
		if i == 1 {
			proxy = snapshot.Secure
		}
		_, err := networksetup("-set"+kind, snapshot.Service, proxy.Server, strconv.Itoa(proxy.Port), "off")
		errs = append(errs, err)
		state := "off"
		if proxy.Enabled && err == nil {
			state = "on"
		}
		_, err = networksetup("-set"+kind+"state", snapshot.Service, state)
		errs = append(errs, err)
	}
	domains := snapshot.Bypass
	if len(domains) == 0 {
		domains = []string{"Empty"}
	}
	_, err := networksetup(append([]string{"-setproxybypassdomains", snapshot.Service}, domains...)...)
	return errors.Join(append(errs, err)...)
}

func (p platform) apply(settings Settings, address string) error {
	var backup []darwinServiceProxy
	f, err := os.Open(p.backupPath)
	switch {
	case err == nil:
		err = readJSON(f, &backup)
		f.Close()
		if err != nil {
			return fmt.Errorf("无法读取代理备份: %w", err)
		}
		if len(backup) == 0 {
			return errors.New("macOS 代理备份为空")
		}
	case !errors.Is(err, os.ErrNotExist):
		return err
	}

	// networksetup can report authentication but cannot export its credentials.
	// Leave any such proxy untouched so it can never be replaced irreversibly.
	saved := make(map[string]darwinServiceProxy, len(backup))
	for _, snapshot := range backup {
		if snapshot.Service == "" || snapshot.Web.Authenticated || snapshot.Secure.Authenticated ||
			snapshot.Web.Port < 0 || snapshot.Web.Port > 65535 ||
			snapshot.Secure.Port < 0 || snapshot.Secure.Port > 65535 {
			return errors.New("macOS 代理备份包含无法恢复的设置")
		}
		saved[snapshot.Service] = snapshot
	}
	if !settings.SystemProxy {
		return p.restoreDarwinProxy(backup)
	}

	host, port, err := net.SplitHostPort(address)
	if err != nil {
		return err
	}
	number, err := strconv.Atoi(port)
	if err != nil || host == "" || number < 1 || number > 65535 {
		return errors.New("本地代理地址无效")
	}
	output, err := networksetup("-listallnetworkservices")
	if err != nil {
		return err
	}
	services := darwinNetworkServices(output)
	if len(services) == 0 {
		return errors.New("未找到启用的 macOS 网络服务")
	}
	previousCount := len(backup)
	for _, service := range services {
		if _, ok := saved[service]; ok {
			continue
		}
		snapshot, err := readDarwinServiceProxy(service)
		if err != nil {
			return fmt.Errorf("无法备份 %s 的代理设置: %w", service, err)
		}
		if snapshot.Web.Authenticated || snapshot.Secure.Authenticated {
			return fmt.Errorf("%s 已配置需要认证的代理，无法安全备份其凭据", service)
		}
		saved[service] = snapshot
		backup = append(backup, snapshot)
	}
	if len(backup) != previousCount {
		if err := writeJSON(p.backupPath, backup); err != nil {
			return fmt.Errorf("无法保存代理备份: %w", err)
		}
	}
	proxy := darwinProxy{Enabled: true, Server: host, Port: number}
	for _, service := range services {
		next := darwinServiceProxy{Service: service, Web: proxy, Secure: proxy,
			Bypass: darwinProxyBypass(saved[service].Bypass, settings.ProxyBypass)}
		if err := writeDarwinServiceProxy(next); err != nil {
			return errors.Join(fmt.Errorf("无法更新 %s 的代理设置: %w", service, err), p.restoreDarwinProxy(backup))
		}
	}
	return nil
}

func (snapshot darwinServiceProxy) matches(current darwinServiceProxy) bool {
	return current.Web == snapshot.Web && current.Secure == snapshot.Secure && slices.Equal(current.Bypass, snapshot.Bypass)
}

func (p platform) restoreDarwinProxy(backup []darwinServiceProxy) error {
	if len(backup) == 0 {
		return nil
	}
	var errs []error
	for _, snapshot := range backup {
		current, err := readDarwinServiceProxy(snapshot.Service)
		if err == nil && snapshot.matches(current) {
			continue
		}
		err = writeDarwinServiceProxy(snapshot)
		if err == nil {
			current, err = readDarwinServiceProxy(snapshot.Service)
			if err == nil && !snapshot.matches(current) {
				err = errors.New("系统代理设置与备份不一致")
			}
		}
		if err != nil {
			errs = append(errs, fmt.Errorf("无法恢复 %s 的代理设置: %w", snapshot.Service, err))
		}
	}
	if err := errors.Join(errs...); err != nil {
		return err
	}
	if err := os.Remove(p.backupPath); !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}
