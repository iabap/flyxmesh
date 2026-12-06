package main

import (
	"context"
	"errors"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

func newFailoverFixture(t *testing.T) *app {
	t.Helper()
	cfg := defaults()
	cfg.AutoFailover, cfg.Active = true, "primary"
	cfg.Feeds = []Feed{{ID: "subscription"}, {ID: "other"}}
	for _, p := range []Profile{
		{ID: "primary", Name: "主节点", Feed: "subscription"},
		{ID: "other", Name: "其他订阅节点", Feed: "other"},
		{ID: "same-failed", Name: "同订阅备用一", Feed: "subscription"},
		{ID: "same", Name: "同订阅备用二", Feed: "subscription"},
		{ID: "manual", Name: "手动选择"},
	} {
		p.Host, p.Port = "node.example.com", 443
		cfg.Profiles = append(cfg.Profiles, p)
	}
	dir := t.TempDir()
	run := &gatedRuntime{stopping: make(chan struct{}), release: make(chan struct{})}
	close(run.release)
	return &app{cfg: cfg, run: run, path: filepath.Join(dir, "pxlocal.json"),
		platform: platform{backupPath: filepath.Join(dir, "proxy-backup.json")}}
}

func TestFailoverDebounceAndSubscriptionPriority(t *testing.T) {
	a := newFailoverFixture(t)
	t.Cleanup(func() { _ = a.shutdown() })
	var calls []string
	unhealthy := true
	probe := func(_ context.Context, _ Config, node failoverNode) error {
		calls = append(calls, node.id)
		if node.id == "same-failed" || node.id == "primary" && unhealthy {
			return errors.New("test failure")
		}
		return nil
	}
	var state failoverState
	tick := func() { a.checkFailover(t.Context(), probe, &state) }
	tick()
	unhealthy = false
	tick()
	unhealthy = true
	tick()
	cfg, _ := a.routing()
	if cfg.Active != "primary" || !slices.Equal(calls, []string{"primary", "primary", "primary"}) {
		t.Fatalf("a transient failure changed node: %s, probes %v", cfg.Active, calls)
	}
	calls = nil
	tick()
	cfg, _ = a.routing()
	if cfg.Active != "same" || !slices.Equal(calls, []string{"primary", "same-failed", "same"}) {
		t.Fatalf("auto failover chose %s, probes %v", cfg.Active, calls)
	}
	saved, err := loadConfig(a.path)
	if err != nil || saved.Active != "same" {
		t.Fatalf("active node wasn't persisted: %s, %v", saved.Active, err)
	}
	logs := a.logs.list()
	if len(logs) != 1 || logs[0].Level != "WARN" || !strings.Contains(logs[0].Message, "同订阅备用二") ||
		strings.Contains(logs[0].Message, "node.example.com") {
		t.Fatalf("unexpected failover log: %+v", logs)
	}
	if strings.Contains(a.logs.diagnostics("running", "rule", "https", nil), "同订阅备用二") {
		t.Fatal("diagnostics exposed the backup node name")
	}
}

func TestFailoverDiscardsProbeAfterManualSelection(t *testing.T) {
	a := newFailoverFixture(t)
	t.Cleanup(func() { _ = a.shutdown() })
	started, done := make(chan struct{}), make(chan struct{})
	probe := func(ctx context.Context, _ Config, node failoverNode) error {
		if node.id == "primary" {
			return errors.New("test failure")
		}
		close(started)
		<-ctx.Done()
		return nil // The result arrived as the manual selection was committed.
	}
	var state failoverState
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	a.checkFailover(ctx, probe, &state)
	go func() {
		defer close(done)
		a.checkFailover(ctx, probe, &state)
	}()
	select {
	case <-started:
	case <-ctx.Done():
		t.Fatal("candidate probe never started")
	}
	if err := a.action("select", actionInput{ID: "manual"}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-done:
		if ctx.Err() != nil {
			t.Fatal("manual selection did not cancel the candidate probe")
		}
	case <-ctx.Done():
		t.Fatal("candidate probe did not exit")
	}
	cfg, _ := a.routing()
	if cfg.Active != "manual" {
		t.Fatalf("stale candidate replaced the manual selection with %s", cfg.Active)
	}
}

func TestFailoverMonitorStopsWithApp(t *testing.T) {
	a := newFailoverFixture(t)
	previous := failoverInterval
	failoverInterval = 2 * time.Millisecond
	t.Cleanup(func() { failoverInterval = previous })
	started, exited := make(chan struct{}), make(chan struct{})
	a.startFailover(func(ctx context.Context, _ Config, _ failoverNode) error {
		close(started)
		<-ctx.Done()
		close(exited)
		return ctx.Err()
	})
	select {
	case <-started:
	case <-time.After(time.Second):
		t.Fatal("periodic probe did not start")
	}
	stopped := make(chan error, 1)
	go func() { stopped <- a.shutdown() }()
	select {
	case err := <-stopped:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(time.Second):
		t.Fatal("shutdown did not cancel and join the monitor")
	}
	for _, done := range []chan struct{}{exited, a.failoverDone} {
		select {
		case <-done:
		default:
			t.Fatal("shutdown returned with the monitor still running")
		}
	}
}

func TestFailoverLimitsCandidatesAndThrottlesWarning(t *testing.T) {
	a := newFailoverFixture(t)
	t.Cleanup(func() { _ = a.shutdown() })
	for i := 0; i < 8; i++ {
		a.cfg.Profiles = append(a.cfg.Profiles, Profile{ID: uniqueID(), Feed: "subscription"})
	}
	calls := 0
	probe := func(_ context.Context, _ Config, _ failoverNode) error {
		calls++
		return errors.New("test failure")
	}
	var state failoverState
	for range 4 {
		a.checkFailover(t.Context(), probe, &state)
	}
	if calls != 16 || len(a.logs.list()) != 1 {
		t.Fatalf("unexpected probe or warning count: %d, %v", calls, a.logs.list())
	}
}
