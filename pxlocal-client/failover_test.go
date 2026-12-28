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

func TestFailoverRespectsXrayPolicyGroups(t *testing.T) {
	const groups = `
proxy-groups:
  - {name: 节点选择, type: select, proxies: [West, East, 自动选择]}
  - {name: AI 服务, type: select, proxies: [节点选择, West, East]}
  - {name: 自动选择, type: url-test, proxies: [West, East]}
rules: ["MATCH,节点选择"]
`
	a := xrayGroupFixture(t, groups)
	a.cfg.AutoFailover = true
	a.cfg.migrateSources("")
	if err := a.selectXrayGroup(&a.cfg, "节点选择", "East"); err != nil {
		t.Fatal(err)
	}
	if err := a.selectXrayGroup(&a.cfg, "AI 服务", "West"); err != nil {
		t.Fatal(err)
	}
	a.cfg.rememberSource()
	active, policy, compiled, _ := a.xrayRuleConfig(a.cfg)
	if active.Name != "East" || policy.proxies["AI 服务"].Now != "West" {
		t.Fatal("service selection changed the primary node")
	}
	calls := 0
	probe := func(context.Context, Config, failoverNode) error {
		calls++
		return errors.New("test failure")
	}
	for _, mode := range []string{"rule", "global"} {
		a.cfg.Mode = mode
		run := &xrayRuntime{hasPolicyGroups: len(policy.groups) != 0}
		if mode == "rule" {
			run.routing = newXrayRouting(a.cfg, policy, compiled)
		}
		a.run = run
		state := failoverState{failures: 1}
		for range 3 {
			a.checkFailover(t.Context(), probe, &state)
		}
		if calls != 0 || state.failures != 0 || a.cfg.XrayGroups["节点选择"] != "East" || a.cfg.XrayGroups["AI 服务"] != "West" {
			t.Fatalf("%s: single-node failover ran on a grouped subscription", mode)
		}
	}
	// No groups: retain the user's existing single-node failover setting.
	a.run = &xrayRuntime{}
	a.cfg.Mode = "rule"
	a.cfg.Feeds = slices.Clone(a.cfg.Feeds)
	for i := range a.cfg.Feeds {
		a.cfg.Feeds[i].YAML = ""
	}
	a.checkFailover(t.Context(), probe, &failoverState{})
	if calls != 1 {
		t.Fatalf("expected a probe on the flat subscription, got %d", calls)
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

func TestFailoverSkipsSingleNodeAndIgnoresFilteredBackups(t *testing.T) {
	a := newFailoverFixture(t)
	t.Cleanup(func() { _ = a.shutdown() })
	a.cfg.Feeds[0].ExcludeKeywords = []string{"/备用[一二]/"}
	state := failoverState{revision: a.revision, failures: 1}
	a.checkFailover(t.Context(), func(context.Context, Config, failoverNode) error {
		t.Fatal("the only visible node should not be probed")
		return nil
	}, &state)
	if state.failures != 0 || len(a.logs.list()) != 0 {
		t.Fatalf("ineligible source retained a failure or warning: %+v", state)
	}

	a.cfg.Feeds[0].ExcludeKeywords = []string{"备用一"}
	active, backups := a.failoverNodes(a.cfg)
	if active.id != "primary" || len(backups) != 1 || backups[0].id != "same" {
		t.Fatal("expected only the visible backup from the current source")
	}
}

func TestFailoverAlwaysFindsLatePrimary(t *testing.T) {
	a := newFailoverFixture(t)
	t.Cleanup(func() { _ = a.shutdown() })
	for range 12 {
		a.cfg.Profiles = append(a.cfg.Profiles, Profile{ID: uniqueID(), Feed: "subscription"})
	}
	last := a.cfg.Profiles[len(a.cfg.Profiles)-1]
	a.cfg.Active = last.ID
	current, candidates := a.failoverNodes(a.cfg)
	if current.id != last.ID || len(candidates) != failoverCandidateLimit || candidates[0].id != "primary" {
		t.Fatal("candidate cap must not hide a later primary or reorder backups")
	}
}
