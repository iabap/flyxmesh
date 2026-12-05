package main

import (
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"sync"
	"testing"
	"time"
)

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
