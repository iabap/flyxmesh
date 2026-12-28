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

func TestRuntimeSessionStart(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "pxlocal.json")}
	run := &proxyRuntime{}
	before := time.Now().Unix()
	a.commitRuntime(run, nil)
	if started := a.statusLockedSnapshot().StartedAt; started < before || started > time.Now().Unix() {
		t.Fatalf("invalid session start %d", started)
	}
	a.runSince = time.Now().Add(-time.Hour)
	start := a.runSince
	if err := a.action("theme", actionInput{Theme: "dark"}); err != nil {
		t.Fatal(err)
	}
	if a.runSince != start || a.statusLockedSnapshot().StartedAt != start.Unix() {
		t.Fatal("a UI preference reset the runtime start")
	}
	a.detachRuntime()
	if a.statusLockedSnapshot().StartedAt != 0 {
		t.Fatal("detached runtime reported a session")
	}
	a.commitRuntime(nil, nil)
	if a.statusLockedSnapshot().StartedAt != 0 || !a.runSince.IsZero() {
		t.Fatal("stopped runtime reported a session")
	}
}

func TestSidebarPreferenceStaysLocalAndPreservesTheRunningRoute(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
	a.cfg.Theme, a.cfg.NodeList = "dark", true
	run := &proxyRuntime{}
	a.commitRuntime(run, nil)
	a.failoverProbeCancel = func() { t.Error("sidebar change cancelled a probe") }
	revision, site, start := a.revision, a.siteRevision, a.runSince
	for _, value := range []string{"rail", "full", "auto", "rail"} {
		payload, _ := json.Marshal(actionInput{Sidebar: value})
		res := desktopControlRequest(a, http.MethodPost, "/api/sidebar", string(payload))
		if res.Code != http.StatusOK {
			t.Fatal(res.Body.String())
		}
		want := value
		if want == "auto" {
			want = ""
		}
		saved, err := loadConfig(a.path)
		if err != nil || saved.Sidebar != want || saved.Theme != "dark" || !saved.NodeList {
			t.Fatalf("sidebar %q failed to persist alongside theme and list settings: %v", value, err)
		}
		if a.statusLockedSnapshot().Sidebar != want || a.run != run || a.runSince != start || a.revision != revision || a.siteRevision != site {
			t.Fatal("sidebar preference did not propagate in place")
		}
	}
	for _, value := range []string{"", "off", "horizontal"} {
		if err := a.action("sidebar", actionInput{Sidebar: value}); err == nil || a.cfg.Sidebar != "rail" {
			t.Errorf("accepted invalid sidebar layout %q", value)
		}
	}
	if encoded, err := json.Marshal(a.exportBackup(true).Data); err != nil || strings.Contains(string(encoded), `"sidebar"`) {
		t.Fatalf("sidebar layout must stay on this device: %v", err)
	}
	a.path = t.TempDir()
	if err := a.action("sidebar", actionInput{Sidebar: "full"}); err == nil || a.cfg.Sidebar != "rail" {
		t.Fatal("published a preference before writing it")
	}
}

func TestAppearanceChangesKeepNetworkRevisionAndSupportSystem(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
	a.cfg.NodeList = true
	a.failoverProbeCancel = func() { t.Error("appearance change cancelled a probe") }
	revision, site := a.revision, a.siteRevision
	for _, option := range []string{"dark", "system", "light", "system"} {
		req, _ := json.Marshal(actionInput{Theme: option})
		res := desktopControlRequest(a, http.MethodPost, "/api/theme", string(req))
		if res.Code != http.StatusOK {
			t.Fatal(res.Body.String())
		}
		want := option
		if want == "system" {
			want = ""
		}
		c, err := loadConfig(a.path)
		if err != nil || c.Theme != want || !c.NodeList || a.cfg.Theme != want || a.revision != revision || a.siteRevision != site {
			t.Fatalf("theme %q changed another preference or invalidated a route: %v", option, err)
		}
		var snapshot map[string]any
		s := desktopControlRequest(a, http.MethodGet, "/api/status", "")
		if json.Unmarshal(s.Body.Bytes(), &snapshot) != nil || snapshot["theme"] != want {
			t.Errorf("other window cannot observe %q: %s", option, s.Body)
		}
	}
	if err := a.action("theme", actionInput{Theme: "other"}); err == nil {
		t.Fatal("accepted an unknown appearance")
	}
	a.path = t.TempDir()
	if err := a.action("theme", actionInput{Theme: "dark"}); err == nil || a.cfg.Theme != "" {
		t.Fatal("appearance changed despite failed persistence")
	}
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

func TestIntegrationOnlyChangesTheRequestedOption(t *testing.T) {
	setTestElevation(t, true)
	cfg := defaults()
	cfg.Engine = "mihomo"
	cfg.Settings = Settings{SystemProxy: true, ProxyBypass: "fresh.example.test", Hotkeys: HotkeySettings{ToggleWindow: "Ctrl+Alt+F3"}}
	a := &app{cfg: cfg, path: filepath.Join(t.TempDir(), "pxlocal.json")}
	previous := false
	enable := actionInput{Name: "tun", Engine: cfg.Engine, Enabled: true, PreviousSystemProxy: &previous}
	if err := a.action("integration", enable); err == nil || a.cfg.Settings != cfg.Settings {
		t.Fatalf("stale system proxy value was accepted: %v", err)
	}
	previous = true
	enable.Engine = "singbox"
	if err := a.action("integration", enable); err == nil || a.cfg.Settings != cfg.Settings {
		t.Fatalf("stale core was accepted: %v", err)
	}
	enable.Engine = cfg.Engine
	expected := cfg.Settings
	expected.TUN, expected.SystemProxy = true, false
	if err := a.action("integration", enable); err != nil || a.cfg.Settings != expected {
		t.Fatalf("TUN changed unrelated preferences: %+v, %v", a.cfg.Settings, err)
	}
	setTestElevation(t, false)
	a.cfg.Engine = "https"
	expected.TUN = false
	if err := a.action("integration", actionInput{Name: "tun"}); err != nil || a.cfg.Settings != expected {
		t.Fatalf("could not clear inactive preference: %+v, %v", a.cfg.Settings, err)
	}
	if err := a.action("integration", actionInput{Name: "unknown"}); err == nil || a.cfg.Settings != expected {
		t.Fatalf("unsupported option: %v", err)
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
		if snapshot := a.statusLockedSnapshot(); snapshot.Running || !snapshot.PortConflict || snapshot.ConflictPort != port {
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

func TestStaleConnectionActionsCannotReplaceARecoveredEngine(t *testing.T) {
	cfg := defaults()
	cfg.Engine = "mihomo"
	a := &app{cfg: cfg, revision: 16}
	stale := uint64(15)
	for _, action := range []string{"run", "fallback", "engine", "mode"} {
		if err := a.action(action, actionInput{PreviousRevision: &stale, Running: true, Engine: "https", Mode: "direct"}); err == nil {
			t.Fatalf("accepted stale %s", action)
		}
		if a.cfg.Engine != cfg.Engine || a.cfg.Mode != cfg.Mode || a.revision != 16 || a.run != nil || a.fault != nil {
			t.Fatalf("stale %s changed the recovered session", action)
		}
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
