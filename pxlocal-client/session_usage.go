package main

import (
	"context"
	"errors"
	"math"
	"net/http"
	"sync"
	"time"
)

// Only aggregate counters from this runtime are retained. A stopped summary
// is in process memory, never part of a config, log, or exported backup.
type sessionUsage struct {
	Up         int64 `json:"up"`
	Down       int64 `json:"down"`
	RecordedAt int64 `json:"recorded_at"`
	Seconds    int64 `json:"seconds"`
}

func (rate *trafficRate) live(now time.Time) *trafficRate {
	if rate == nil || now.Sub(rate.measured) > 5500*time.Millisecond {
		return nil
	}
	return rate
}

type sessionCounters struct {
	mu                 sync.Mutex
	when               time.Time
	up, down           int64
	totalUp, totalDown int64
}

func counterTotal(total, previous, current int64) int64 {
	delta := current
	if current >= previous {
		delta -= previous
	}
	if delta > math.MaxInt64-total {
		return math.MaxInt64
	}
	return total + delta
}

// A core can reset its byte counters without ending the user's session.
// Discard invalid or delayed readings independently of the displayed rates.
func (c *sessionCounters) record(up, down int64, at time.Time) {
	if up < 0 || down < 0 || at.IsZero() {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if !at.After(c.when) {
		return
	}
	c.totalUp = counterTotal(c.totalUp, c.up, up)
	c.totalDown = counterTotal(c.totalDown, c.down, down)
	c.up, c.down, c.when = up, down, at
}

func (c *sessionCounters) usage(start time.Time) *sessionUsage {
	c.mu.Lock()
	defer c.mu.Unlock()
	return measuredUsage(start, c.when, c.totalUp, c.totalDown)
}

func measuredUsage(start, at time.Time, up, down int64) *sessionUsage {
	if at.IsZero() || start.IsZero() || at.Before(start) || up < 0 || down < 0 {
		return nil
	}
	return &sessionUsage{Up: up, Down: down, RecordedAt: at.UnixMilli(), Seconds: int64(at.Sub(start) / time.Second)}
}

func runtimeUsage(run proxyEngine, start, now time.Time) *sessionUsage {
	switch r := run.(type) {
	case *proxyRuntime:
		return measuredUsage(start, now, r.traffic.up.Load(), r.traffic.down.Load())
	case *xrayRuntime:
		return r.counters.usage(start)
	case *mihomoRuntime:
		return r.counters.usage(start)
	}
	return nil
}

// sing-box sends deltas on /traffic. Its cumulative counts are exposed on
// the existing local connections endpoint, including when the UI was hidden.
func (m *mihomoRuntime) finishUsage() {
	if m.engine != "singbox" || m.controller == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 250*time.Millisecond)
	defer cancel()
	var totals connectionTotals
	if err := m.controller.request(ctx, http.MethodGet, "/connections", nil, &totals); err == nil {
		m.recordTotals(totals, time.Now())
	}
}

type connectionTotals struct {
	Upload   *int64 `json:"uploadTotal"`
	Download *int64 `json:"downloadTotal"`
}

func (m *mihomoRuntime) recordTotals(t connectionTotals, at time.Time) {
	if t.Upload != nil && t.Download != nil {
		m.counters.record(*t.Upload, *t.Download, at)
	}
}

func (a *app) clearSessionUsage(previous *uint64) error {
	a.opMu.Lock()
	defer a.opMu.Unlock()
	a.mu.Lock()
	defer a.mu.Unlock()
	if previous == nil || *previous != a.revision || a.run != nil || a.switching {
		return errors.New("连接状态已变化，请刷新后重试")
	}
	a.lastUsage = nil
	return nil
}
