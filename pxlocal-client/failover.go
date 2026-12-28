package main

import (
	"context"
	"strings"
	"time"
)

var failoverInterval = 30 * time.Second

const failoverCandidateLimit = 6

type failoverNode struct {
	id, name string
	https    Profile
	xray     xrayNode
}

type failoverProbe func(context.Context, Config, failoverNode) error

func (a *app) startFailover(probe failoverProbe) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.closing || a.failoverDone != nil {
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	a.failoverCancel, a.failoverDone = cancel, done
	interval := failoverInterval
	go func() {
		defer close(done)
		ticker := time.NewTicker(interval)
		defer ticker.Stop()
		var state failoverState
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				a.checkFailover(ctx, probe, &state)
			}
		}
	}()
}

func (a *app) probeFailoverNode(ctx context.Context, cfg Config, node failoverNode) error {
	ctx, cancel := context.WithTimeout(ctx, 17*time.Second)
	defer cancel()
	if cfg.Engine == "xray" {
		_, err := a.measureXray(ctx, node.xray, cfg.DelayTestURL)
		return err
	}
	_, err := measureHTTPS(ctx, node.https)
	return err
}

func (a *app) failoverNodes(cfg Config) (failoverNode, []failoverNode) {
	var current failoverNode
	var candidates []failoverNode
	if cfg.Engine == "xray" {
		nodes := a.xrayNodes(cfg)
		active := selectedXrayNode(cfg.XrayActive, nodes)
		for _, n := range nodes {
			node := failoverNode{id: n.ID, name: n.Name, xray: n}
			if n.ID == active.ID {
				current = node
			} else if len(candidates) < failoverCandidateLimit {
				candidates = append(candidates, node)
			}
			if current.id != "" && len(candidates) == failoverCandidateLimit {
				break
			}
		}
	} else {
		sourceID := cfg.sourceID()
		filter := cfg.profileFilter(sourceID)
		for _, p := range cfg.Profiles {
			if p.Feed != sourceID || filter.matches(p.Name) {
				continue
			}
			node := failoverNode{id: p.ID, name: p.Name, https: p}
			if p.ID == cfg.Active {
				current = node
			} else if len(candidates) < failoverCandidateLimit {
				candidates = append(candidates, node)
			}
			if current.id != "" && len(candidates) == failoverCandidateLimit {
				break
			}
		}
	}
	return current, candidates
}

type failoverState struct {
	revision uint64
	failures int
	lastWarn time.Time
}

func (a *app) checkFailover(parent context.Context, probe failoverProbe, state *failoverState) {
	a.mu.Lock()
	cfg, revision := a.cfg, a.revision
	// When Xray has groups, probing XrayActive can test a different path from the chosen
	// group, and selecting a backup would overwrite the user's selector.
	xray, _ := a.run.(*xrayRuntime)
	if a.closing || a.switching || a.run == nil || !cfg.AutoFailover || cfg.Mode == "direct" ||
		(xray != nil && xray.hasPolicyGroups) ||
		(cfg.Engine != "https" && cfg.Engine != "xray") || parent.Err() != nil {
		a.mu.Unlock()
		*state = failoverState{}
		return
	}
	ctx, cancel := context.WithCancel(parent)
	a.failoverProbeCancel = cancel
	a.mu.Unlock()
	defer func() {
		cancel()
		a.mu.Lock()
		a.failoverProbeCancel = nil
		a.mu.Unlock()
	}()
	if state.revision != revision {
		*state = failoverState{revision: revision}
	}
	current, candidates := a.failoverNodes(cfg)
	if ctx.Err() != nil || current.id == "" || len(candidates) == 0 || probe(ctx, cfg, current) == nil {
		state.failures = 0
		return
	}
	if ctx.Err() != nil {
		return
	}
	state.failures++
	if state.failures < 2 {
		return
	}
	state.failures = 0
	for _, node := range candidates {
		if ctx.Err() != nil {
			return
		}
		if probe(ctx, cfg, node) != nil {
			continue
		}
		a.opMu.Lock()
		// A manual change that committed while the probe ran has canceled ctx.
		if ctx.Err() == nil {
			err := a.updateConfig(func(next *Config) error {
				if cfg.Engine == "xray" {
					return a.selectXrayNode(next, node.id)
				} else {
					next.Active = node.id
				}
				return nil
			})
			if err == nil {
				a.logs.add("WARN", "", "当前节点连续两次探测失败，已自动切换至 "+node.logName())
			} else {
				a.logs.add("WARN", "", "备用节点探测成功，但自动切换失败")
			}
		}
		a.opMu.Unlock()
		return
	}
	if ctx.Err() == nil && time.Since(state.lastWarn) >= 5*time.Minute {
		a.logs.add("WARN", "", "当前节点连续两次探测失败，暂无可用备用节点")
		state.lastWarn = time.Now()
	}
}

func (n failoverNode) logName() string {
	const fallback = "备用节点"
	if !safeCoreLabel.MatchString(n.name) || sensitiveCoreLabel.MatchString(n.name) ||
		strings.ContainsAny(n.name, "./") {
		return fallback
	}
	fields := []string{n.https.Host, n.https.IP, n.https.SNI, n.https.Username, n.https.Password}
	if settings, ok := n.xray.outbound["settings"].(map[string]any); ok {
		for _, key := range []string{"address", "id", "user", "pass", "password"} {
			fields = append(fields, stringField(settings, key))
		}
	}
	for _, value := range fields {
		if value != "" && strings.Contains(strings.ToLower(n.name), strings.ToLower(value)) {
			return fallback
		}
	}
	return n.name
}
