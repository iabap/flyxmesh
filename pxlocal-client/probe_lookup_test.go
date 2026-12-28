package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"slices"
	"strconv"
	"testing"
)

func probeLookupExample() *app {
	cfg := defaults()
	cfg.ActiveFeedID = "east"
	cfg.Feeds = []Feed{{ID: "east", ExcludeKeywords: []string{"/Trial/"}}}
	cfg.Profiles = []Profile{
		{ID: "a", Name: "Hong Kong", Host: "a.test", Port: 443, Feed: "east", Username: "name", Password: "pass"},
		{ID: "b", Name: "Trial", Host: "b.test", Port: 443, Feed: "east"},
		{ID: "c", Name: "Manual", Host: "c.test", Port: 443},
	}
	return &app{cfg: cfg, probes: make(map[string]probeResult)}
}

func TestConcurrentWindowProbesPublishOnlyNewestRequest(t *testing.T) {
	a := probeLookupExample()
	for _, id := range []string{"b", "c", "missing", ""} {
		if a.beginHTTPSProbe(id) != nil {
			t.Fatal("started a probe outside the active visible source")
		}
	}
	first, second := a.beginHTTPSProbe("a"), a.beginHTTPSProbe("a")
	if first == nil || second == nil || first == second {
		t.Fatal("requests did not have distinct owners")
	}
	if err := a.finishHTTPSProbe(t.Context(), second, probeResult{LatencyMS: 25}); err != nil {
		t.Fatal(err)
	}
	if err := a.finishHTTPSProbe(t.Context(), first, probeResult{LatencyMS: 99}); err != nil {
		t.Fatal(err)
	}
	if a.probes["a"].LatencyMS != 25 {
		t.Fatal("earlier request replaced a newer reading")
	}
	canceled := a.beginHTTPSProbe("a")
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if err := a.finishHTTPSProbe(ctx, canceled, probeResult{Error: "timeout"}); !errors.Is(err, context.Canceled) {
		t.Fatal("cancellation was not observed")
	}
	if a.probes["a"].LatencyMS != 25 || len(a.pendingProbes) != 0 {
		t.Fatal("canceled request changed the result or leaked an owner")
	}
}

func TestProbePollingDeltasAndExpiredCursors(t *testing.T) {
	a := probeLookupExample()
	const host, token = "127.0.0.1:7892", "test-token"
	handler := a.controlHandler(host, token, func() {})
	read := func(cursor string) status {
		t.Helper()
		path := "/api/status"
		if cursor != "" {
			path += "?probes_after=" + cursor
		}
		req := httptest.NewRequest(http.MethodGet, path, nil)
		req.Host = host
		req.Header.Set("X-PxLocal-Token", token)
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, req)
		var snapshot status
		if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &snapshot) != nil {
			t.Fatalf("invalid status response %d", w.Code)
		}
		return snapshot
	}
	a.saveProbeLocked("a", probeResult{LatencyMS: 11})
	a.saveProbeLocked("c", probeResult{LatencyMS: 13})
	for _, cursor := range []string{"", "invalid", "-1", "3000"} {
		if full := read(cursor); full.ProbeDelta || full.ProbeCursor != 2 || len(full.Probes) != 2 {
			t.Fatal("a missing, invalid or future cursor requires a full snapshot")
		}
	}
	if idle := read("2"); !idle.ProbeDelta || len(idle.Probes) != 0 || idle.Probes == nil {
		t.Fatal("unchanged results were repeated")
	}
	a.saveProbeLocked("a", probeResult{LatencyMS: 21})
	a.saveProbeLocked("a", probeResult{LatencyMS: 23})
	if delta := read("2"); !delta.ProbeDelta || delta.ProbeCursor != 4 || len(delta.Probes) != 1 || delta.Probes["a"].LatencyMS != 23 {
		t.Fatal("repeated updates were not coalesced")
	}
	for range len(a.probeHistory.recent) {
		a.saveProbeLocked("a", probeResult{LatencyMS: 32})
	}
	if !read("4").ProbeDelta || read("3").ProbeDelta || len(read("3").Probes) != 2 {
		t.Fatal("incorrect ring buffer boundary")
	}
	last := read("")
	next := a.cfg
	next.Profiles = slices.Clone(a.cfg.Profiles[:2])
	a.refreshProbeLookupLocked(next)
	a.cfg = next
	replaced := read(strconv.FormatUint(last.ProbeCursor, 10))
	if replaced.ProbeDelta || len(replaced.Probes) != 1 || replaced.Probes["a"].LatencyMS != 32 {
		t.Fatal("deletion must invalidate the old map")
	}
	a.saveProbeLocked("a", probeResult{LatencyMS: 37})
	if delta := read(strconv.FormatUint(replaced.ProbeCursor, 10)); !delta.ProbeDelta || delta.Probes["a"].LatencyMS != 37 {
		t.Fatal("a fresh client should resume receiving deltas")
	}
}

func TestProbeResultsFollowUnchangedProfilesOnly(t *testing.T) {
	a := probeLookupExample()
	pending := a.beginHTTPSProbe("a")
	a.recordProbe(a.cfg.Profiles[2], 0, nil)
	a.recordProbe(a.cfg.Profiles[0], 0, nil)
	next := a.cfg
	next.Profiles = slices.Clone(a.cfg.Profiles)
	slices.Reverse(next.Profiles)
	next.Profiles[2].Password = "updated"
	a.refreshProbeLookupLocked(next)
	a.cfg = next
	if _, ok := a.probes["c"]; !ok || len(a.probes) != 1 {
		t.Fatal("failed to prune only the changed result after reordering")
	}
	if err := a.finishHTTPSProbe(t.Context(), pending, probeResult{LatencyMS: 17}); err == nil {
		t.Fatal("obsolete profile returned a result")
	}
	if len(a.probes) != 1 || len(a.pendingProbes) != 0 {
		t.Fatal("published a result after credential rotation")
	}
	pending = a.beginHTTPSProbe("a")
	if pending == nil || pending.Password != "updated" {
		t.Fatal("lookup did not match the new snapshot")
	}
	next.ActiveFeedID = ""
	a.refreshProbeLookupLocked(next)
	a.cfg = next
	if err := a.finishHTTPSProbe(t.Context(), pending, probeResult{LatencyMS: 17}); err == nil {
		t.Fatal("published a result for another source")
	}
	if a.beginHTTPSProbe("c") == nil {
		t.Fatal("wrong active source after refresh")
	}
}
