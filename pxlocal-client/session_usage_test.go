package main

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestSessionCounterResetMissedAndLateReadings(t *testing.T) {
	t0 := time.Unix(1000, 0)
	var c sessionCounters
	if c.usage(t0) != nil {
		t.Fatal("reported an unread counter as zero usage")
	}
	c.record(150, 100, t0.Add(time.Second))
	c.record(50, 400, t0.Add(3*time.Second))
	c.record(10, 250, t0.Add(2*time.Second))
	c.record(-1, 20, t0.Add(4*time.Second))
	c.record(80, 12, t0.Add(6*time.Second))
	want := sessionUsage{Up: 230, Down: 412, RecordedAt: t0.Add(6 * time.Second).UnixMilli(), Seconds: 6}
	if got := c.usage(t0); got == nil || *got != want {
		t.Fatalf("incorrect usage: %+v", got)
	}
	if c.usage(t0.Add(time.Minute)) != nil {
		t.Fatal("old counters crossed a session boundary")
	}
	c.record(math.MaxInt64, math.MaxInt64, t0.Add(10*time.Second))
	if got := c.usage(t0); got.Up != math.MaxInt64 || got.Down != math.MaxInt64 {
		t.Fatal("counter overflow")
	}
}

func TestMihomoTotalsAreNotRates(t *testing.T) {
	t0 := time.Unix(1000, 0)
	r := &mihomoRuntime{engine: "mihomo"}
	r.acceptTraffic([]byte(`{"up":12,"down":25,"upTotal":300,"downTotal":600}`), t0.Add(time.Second))
	if rate := r.traffic.Load().live(t0.Add(2 * time.Second)); rate == nil || rate.Up != 12 || rate.Down != 25 {
		t.Fatalf("missing rate: %+v", rate)
	}
	r.acceptTraffic([]byte(`{"up":30,"down":40}`), t0.Add(2*time.Second))
	if use := runtimeUsage(r, t0, t0.Add(3*time.Second)); use == nil || use.Up != 300 || use.Down != 600 || use.Seconds != 1 {
		t.Fatalf("rate-only response damaged actual usage: %+v", use)
	}
	if r.traffic.Load().live(t0.Add(8*time.Second)) != nil {
		t.Fatal("stream stopped but speed remained live")
	}
	for _, line := range []string{"{}", "null", `{"up":-8,"down":2}`, `{"down":1}`} {
		r.acceptTraffic([]byte(line), t0.Add(9*time.Second))
		if r.traffic.Load() != nil {
			t.Errorf("accepted bad reading %s", line)
		}
	}
}

func TestSingboxTotalsUseLocalSnapshotOnly(t *testing.T) {
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/connections" || r.Method != "GET" {
			t.Errorf("unexpected endpoint %s %s", r.Method, r.URL.Path)
		}
		fmt.Fprint(w, `{"downloadTotal":827361,"uploadTotal":12345,"connections":[{"id":"private-id","metadata":{"host":"private.example"}}]}`)
	}))
	defer s.Close()
	r := &mihomoRuntime{engine: "singbox", controller: newMihomoController(strings.TrimPrefix(s.URL, "http://"), "")}
	start := time.Now().Add(-time.Minute)
	view, err := r.overview(context.Background())
	if err != nil || view.Connections != 1 {
		t.Fatalf("overview: %+v %v", view, err)
	}
	before := runtimeUsage(r, start, time.Now())
	r.finishUsage()
	after := runtimeUsage(r, start, time.Now())
	if before == nil || after == nil || after.Up != 12345 || after.Down != 827361 || after.Up != before.Up || after.Down != before.Down || after.Seconds < 60 {
		t.Fatalf("totals: %+v %+v", before, after)
	}
	payload, _ := json.Marshal(after)
	if strings.Contains(string(payload), "private") {
		t.Fatal("connection detail exposed")
	}
}

func TestSessionUsageSurvivesStopButNotReconnect(t *testing.T) {
	r := &proxyRuntime{}
	r.traffic.up.Store(81)
	r.traffic.down.Store(501)
	a := &app{cfg: defaults(), revision: 4, run: r, runSince: time.Now().Add(-64 * time.Second)}
	current := a.statusLockedSnapshot()
	if current.Usage == nil || current.Usage.Down != 501 || current.LastUsage != nil {
		t.Fatalf("running snapshot: %+v", current)
	}
	a.detachRuntime()
	if a.statusLockedSnapshot().LastUsage != nil {
		t.Fatal("transient reload exposed a completed session")
	}
	a.commitRuntime(nil, nil)
	stopped := a.statusLockedSnapshot()
	if stopped.Usage != nil || stopped.LastUsage == nil || stopped.LastUsage.Seconds < 64 || stopped.LastUsage.Up != 81 {
		t.Fatalf("stopped snapshot: %+v", stopped)
	}
	if err := a.clearSessionUsage(&current.Revision); err == nil || a.lastUsage == nil {
		t.Fatal("stale action cleared a new session")
	}
	posted := desktopControlRequest(a, "POST", "/api/clear-session-usage", fmt.Sprintf(`{"previous_revision":%d}`, stopped.Revision))
	if posted.Code != 200 || a.statusLockedSnapshot().LastUsage != nil {
		t.Fatal("clear failed")
	}
	a.lastUsage = stopped.LastUsage
	a.commitRuntime(&xrayRuntime{}, nil)
	if a.lastUsage != nil || a.statusLockedSnapshot().Usage != nil {
		t.Fatal("reconnect did not clear previous usage")
	}
}
