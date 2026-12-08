package main

import (
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func setTestElevation(t *testing.T, elevated bool) {
	t.Helper()
	previous := processElevated
	processElevated = func() bool { return elevated }
	t.Cleanup(func() { processElevated = previous })
}

func TestTUNSettings(t *testing.T) {
	setTestElevation(t, false)
	cfg := defaults()
	cfg.Engine, cfg.Settings.SystemProxy = "mihomo", true
	a := &app{cfg: cfg, path: filepath.Join(t.TempDir(), "pxlocal.json")}
	settings := cfg.Settings
	settings.TUN = true
	apply := func() error { return a.action("settings", actionInput{Settings: settings}) }
	if err := apply(); err == nil || !strings.Contains(err.Error(), "TUN 模式需要管理员权限") {
		t.Fatalf("expected elevation error, got %v", err)
	}
	if a.cfg.Settings != cfg.Settings {
		t.Fatal("rejected action changed settings")
	}
	if _, err := os.Stat(a.path); !os.IsNotExist(err) {
		t.Fatalf("rejected action wrote configuration: %v", err)
	}

	setTestElevation(t, true)
	a.cfg.Engine = "https"
	if err := apply(); err == nil || !strings.Contains(err.Error(), "TUN 模式仅支持 Mihomo 或 sing-box") {
		t.Fatalf("expected unsupported core error, got %v", err)
	}
	a.cfg.Engine = "mihomo"
	if err := apply(); err != nil {
		t.Fatal(err)
	}
	saved, err := loadConfig(a.path)
	if err != nil || !saved.Settings.TUN || saved.Settings.SystemProxy || !a.engineNeedsRestart(cfg, saved) {
		t.Fatalf("TUN activation did not disable system proxy or request restart: %+v, %v", saved.Settings, err)
	}
	if a.statusLockedSnapshot().TUNActive {
		t.Fatal("TUN reported active while proxy is stopped")
	}
	if systemProxySupported {
		if err := apply(); err != nil || !a.cfg.Settings.SystemProxy {
			t.Fatalf("system proxy could not be re-enabled: %v", err)
		}
	}
	if err := a.action("engine", actionInput{Engine: "https"}); err != nil || effectiveTUN(a.cfg) || !a.cfg.Settings.TUN {
		t.Fatalf("switching to HTTPS did not retain the saved TUN preference: %v", err)
	}
	a.cfg.Engine = "singbox"
	a.run = &mihomoRuntime{tunActive: effectiveTUN(a.cfg)}
	if snapshot := a.statusLockedSnapshot(); !snapshot.Elevated || !snapshot.TUNActive {
		t.Fatalf("saved TUN was not restored on a supported core: %+v", snapshot)
	}
}

func TestAllowLANRestartsHTTPSListeners(t *testing.T) {
	listeners, err := reservePorts(0, 0)
	if err != nil {
		t.Fatal(err)
	}
	cfg := defaults()
	cfg.HTTPPort, cfg.SOCKSPort = listenerPort(listeners[0]), listenerPort(listeners[1])
	closeListeners(listeners)
	control, err := listenControl(cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer control.Close()
	dir := t.TempDir()
	a := &app{cfg: cfg, path: filepath.Join(dir, "pxlocal.json"), controlPort: listenerPort(control),
		platform: platform{backupPath: filepath.Join(dir, "proxy-backup.json")}}
	t.Cleanup(func() { _ = a.shutdown() })
	if err := a.setRunning(true); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		enabled bool
		address string
	}{{false, "127.0.0.1"}, {true, "0.0.0.0"}, {false, "127.0.0.1"}} {
		if err := a.action("allow-lan", actionInput{Enabled: tc.enabled}); err != nil {
			t.Fatal(err)
		}
		a.mu.Lock()
		run := a.run.(*proxyRuntime)
		a.mu.Unlock()
		for _, l := range []net.Listener{run.httpListener, run.socks} {
			if got := l.Addr().(*net.TCPAddr).IP.String(); got != tc.address {
				t.Fatalf("allow-lan %v: listener IP = %s, want %s", tc.enabled, got, tc.address)
			}
		}
		if !control.Addr().(*net.TCPAddr).IP.Equal(net.IPv4(127, 0, 0, 1)) {
			t.Fatal("control page is not on loopback")
		}
	}
}

type gatedRuntime struct {
	stopping chan struct{}
	release  chan struct{}
	once     sync.Once
}

func (r *gatedRuntime) close() {
	close(r.stopping)
	<-r.release
}

func (*gatedRuntime) setMode(string) error { return nil }

func TestEngineSwitchKeepsConcurrentReadsResponsive(t *testing.T) {
	listeners, err := reservePorts(0, 0)
	if err != nil {
		t.Fatal(err)
	}
	cfg := defaults()
	cfg.Engine = "xray"
	cfg.HTTPPort, cfg.SOCKSPort = listenerPort(listeners[0]), listenerPort(listeners[1])
	closeListeners(listeners)
	old := &gatedRuntime{stopping: make(chan struct{}), release: make(chan struct{})}
	release := func() { old.once.Do(func() { close(old.release) }) }
	defer release()
	dir := t.TempDir()
	a := &app{cfg: cfg, run: old, path: filepath.Join(dir, "pxlocal.json"),
		platform: platform{backupPath: filepath.Join(dir, "proxy-backup.json")}}
	const host, token = "localhost", "synthetic-control-token"
	handler := a.controlHandler(host, token, func() {})
	await := func(done <-chan error) {
		t.Helper()
		select {
		case err := <-done:
			if err != nil {
				t.Fatal(err)
			}
		case <-time.After(5 * time.Second):
			t.Fatal("operation did not finish")
		}
	}

	switched := make(chan error, 1)
	go func() { switched <- a.action("engine", actionInput{Engine: "https"}) }()
	select {
	case <-old.stopping:
	case <-time.After(5 * time.Second):
		t.Fatal("switch did not start closing the old runtime")
	}

	readers := make(chan struct{})
	go func() {
		var wg sync.WaitGroup
		for range 16 {
			wg.Go(func() {
				for range 15 {
					for _, path := range []string{"/api/state", "/api/status", "/api/logs"} {
						req := httptest.NewRequest(http.MethodGet, path, nil)
						req.Host = host
						req.Header.Set("X-PxLocal-Token", token)
						w := httptest.NewRecorder()
						handler.ServeHTTP(w, req)
						if w.Code != http.StatusOK {
							t.Errorf("%s during switch returned %d", path, w.Code)
							return
						}
						if path == "/api/status" {
							var current status
							if err := json.NewDecoder(w.Body).Decode(&current); err != nil ||
								current.State != "switching" || current.Running {
								t.Errorf("unexpected transition status: %+v (%v)", current, err)
								return
							}
						}
					}
					if current, _ := a.routing(); current.Engine != "xray" {
						t.Errorf("routing published incomplete switch: %s", current.Engine)
						return
					}
				}
			})
		}
		wg.Wait()
		close(readers)
	}()
	select {
	case <-readers:
	case <-time.After(5 * time.Second):
		t.Fatal("status, state, logs or routing blocked while closing the old runtime")
	}

	staleFailure := make(chan error, 1)
	go func() {
		a.listenerFailed(old, "old runtime exited")
		staleFailure <- nil
	}()
	release()
	await(switched)
	await(staleFailure)
	a.mu.Lock()
	current, engine := a.statusLockedSnapshot(), a.cfg.Engine
	a.mu.Unlock()
	if current.State != "running" || current.Revision != 1 || engine != "https" {
		t.Errorf("unexpected committed switch: %s %+v", engine, current)
	}

	stopped := make(chan error, 1)
	go func() { stopped <- a.shutdown() }()
	await(stopped)
	if listenerReady(t.Context(), cfg.HTTPPort) || listenerReady(t.Context(), cfg.SOCKSPort) {
		t.Fatal("shutdown left proxy listeners running")
	}
	if err := a.setRunning(true); err == nil {
		t.Fatal("shutdown allowed the proxy to restart")
	}
}

func TestShutdownDuringRuntimeStop(t *testing.T) {
	old := &gatedRuntime{stopping: make(chan struct{}), release: make(chan struct{})}
	release := func() { old.once.Do(func() { close(old.release) }) }
	defer release()
	a := &app{cfg: defaults(), run: old,
		platform: platform{backupPath: filepath.Join(t.TempDir(), "proxy-backup.json")}}
	stopped := make(chan error, 2)
	go func() { stopped <- a.setRunning(false) }()
	select {
	case <-old.stopping:
	case <-time.After(5 * time.Second):
		t.Fatal("runtime stop did not begin")
	}
	go func() { stopped <- a.shutdown() }()
	failed := make(chan struct{})
	go func() {
		a.listenerFailed(old, "detached runtime exited")
		close(failed)
	}()
	release()
	for range 2 {
		select {
		case err := <-stopped:
			if err != nil {
				t.Fatal(err)
			}
		case <-time.After(5 * time.Second):
			t.Fatal("shutdown and runtime stop deadlocked")
		}
	}
	select {
	case <-failed:
	case <-time.After(5 * time.Second):
		t.Fatal("listener failure handler deadlocked")
	}
	a.mu.Lock()
	current := a.statusLockedSnapshot()
	a.mu.Unlock()
	if current.State != "stopped" || current.Running || current.Fault != "" {
		t.Fatalf("stale listener failure changed shutdown state: %+v", current)
	}
}

func TestReservePortsRetriesUntilReleased(t *testing.T) {
	occupied, err := net.Listen("tcp4", localAddress(0))
	if err != nil {
		t.Fatal(err)
	}
	defer occupied.Close()
	port := listenerPort(occupied)
	release := time.AfterFunc(170*time.Millisecond, func() { _ = occupied.Close() })
	defer release.Stop()

	listeners, err := reservePorts(0, port)
	if err != nil {
		t.Fatalf("did not recover the recently occupied port: %v", err)
	}
	defer closeListeners(listeners)
	if len(listeners) != 2 || listenerPort(listeners[1]) != port {
		t.Fatalf("unexpected reserved listeners: %v", listeners)
	}
}

func TestStartKeepsConfiguredPortsAfterConflict(t *testing.T) {
	occHTTP, err := net.Listen("tcp4", localAddress(0))
	if err != nil {
		t.Fatal(err)
	}
	defer occHTTP.Close()
	socks, err := net.Listen("tcp4", localAddress(0))
	if err != nil {
		t.Fatal(err)
	}
	socksPort := listenerPort(socks)
	occSOCKS, err := net.ListenPacket("udp4", localAddress(socksPort))
	_ = socks.Close()
	if err != nil {
		t.Fatal(err)
	}
	defer occSOCKS.Close()

	dir := t.TempDir()
	cfg := defaults()
	cfg.Engine = "https"
	cfg.Mode = "direct"
	cfg.Settings.SystemProxy = false
	cfg.HTTPPort = listenerPort(occHTTP)
	cfg.SOCKSPort = socksPort
	a := &app{cfg: cfg, path: filepath.Join(dir, "pxlocal.json"),
		platform: platform{backupPath: filepath.Join(dir, "proxy-backup.json")}}
	defer func() { _ = a.shutdown() }()

	if err := writeJSON(a.path, cfg); err != nil {
		t.Fatal(err)
	}
	checkConflict := func(network string, port int) {
		t.Helper()
		err := a.setRunning(true)
		var conflict *proxyPortConflict
		if !errors.As(err, &conflict) || conflict.port != port || conflict.network != network {
			t.Fatalf("expected %s port %d conflict, got %v", network, port, err)
		}
		if snapshot := a.statusLockedSnapshot(); snapshot.Running || !snapshot.PortConflict {
			t.Fatalf("expected a stopped proxy with a port conflict, got %+v", snapshot)
		}
		saved, err := loadConfig(a.path)
		if err != nil || saved.HTTPPort != cfg.HTTPPort || saved.SOCKSPort != cfg.SOCKSPort {
			t.Fatalf("configured ports changed: %d/%d, %v", saved.HTTPPort, saved.SOCKSPort, err)
		}
	}
	checkConflict("TCP", cfg.HTTPPort)
	_ = occHTTP.Close()
	checkConflict("UDP", cfg.SOCKSPort)
	_ = occSOCKS.Close()
	if err := a.setRunning(true); err != nil {
		t.Fatalf("could not reclaim the configured ports: %v", err)
	}
	if !listenerReady(t.Context(), cfg.HTTPPort) || !listenerReady(t.Context(), cfg.SOCKSPort) {
		t.Fatalf("configured ports %d/%d not listening", cfg.HTTPPort, cfg.SOCKSPort)
	}
}

func TestHTTPSProbeErrorDoesNotFlipStatusToError(t *testing.T) {
	cfg := defaults()
	cfg.Engine = "https"
	cfg.Mode = "rule"
	cfg.Active = "node-1"
	cfg.Profiles = []Profile{{ID: "node-1", Name: "US HTTPS", Host: "127.0.0.1", Port: 443}}
	a := &app{
		cfg:    cfg,
		run:    &proxyRuntime{},
		probes: map[string]probeResult{"node-1": {At: time.Now(), Error: "上游拒绝 CONNECT（HTTP 502）"}},
	}
	a.mu.Lock()
	got := a.statusLocked()
	a.mu.Unlock()
	if got != "running" {
		t.Fatalf("expected running status despite single probe error, got %q", got)
	}
	a.mu.Lock()
	a.fault = errors.New("监听端口失败")
	gotFault := a.statusLocked()
	a.mu.Unlock()
	if gotFault != "error" {
		t.Fatalf("expected error status when fault is set, got %q", gotFault)
	}
}

func TestSystemProxyStatusRequiresRunningProxy(t *testing.T) {
	a := &app{cfg: defaults(), run: &proxyRuntime{}}
	if snapshot := a.statusLockedSnapshot(); !snapshot.Running || snapshot.SystemProxyActive {
		t.Fatalf("local listener should run independently of system proxy: %+v", snapshot)
	}
	a.cfg.Settings.SystemProxy = true
	if snapshot := a.statusLockedSnapshot(); snapshot.SystemProxyActive != systemProxySupported {
		t.Fatalf("system proxy should be active only on supported platforms: %+v", snapshot)
	}
	a.run = nil
	if snapshot := a.statusLockedSnapshot(); snapshot.SystemProxyActive {
		t.Fatalf("a saved preference should not show as active while stopped: %+v", snapshot)
	}
}
