package main

import (
	"context"
	"errors"
	"maps"
	"slices"
	"strconv"
	"sync"
)

// The saved profile slice is immutable until applyConfig publishes a new
// snapshot. Index it once per snapshot, not once for every probe result.
type probeLookup struct {
	positions map[string]int
	filter    excludeKeywords
}

func indexProbeNodes(config Config) *probeLookup {
	positions := make(map[string]int, len(config.Profiles))
	for i := range config.Profiles {
		positions[config.Profiles[i].ID] = i
	}
	return &probeLookup{positions: positions, filter: config.profileFilter(config.ActiveFeedID)}
}

func (index *probeLookup) profile(profiles []Profile, id string) (Profile, bool) {
	i, found := index.positions[id]
	if !found {
		return Profile{}, false
	}
	return profiles[i], true
}

func (a *app) probeNodesLocked() *probeLookup {
	if a.probeLookup == nil {
		a.probeLookup = indexProbeNodes(a.cfg)
	}
	return a.probeLookup
}

func (a *app) refreshProbeLookupLocked(next Config) {
	if a.xrayProbes != nil && !a.xrayProbes.matches(next) {
		a.xrayProbes = nil
	}
	if len(a.probes) == 0 && len(a.pendingProbes) == 0 {
		a.probeLookup = nil
		return
	}
	previous, updated := a.probeNodesLocked(), indexProbeNodes(next)
	before := len(a.probes)
	for id := range a.probes {
		old, existed := previous.profile(a.cfg.Profiles, id)
		if current, ok := updated.profile(next.Profiles, id); !ok || !existed || old != current {
			delete(a.probes, id)
		}
	}
	if len(a.probes) != before {
		// A deletion needs a full replacement, even for a client that has
		// skipped a configuration revision while its window was hidden.
		a.probeHistory.push("")
	}
	for id, probe := range a.pendingProbes {
		current, ok := updated.profile(next.Profiles, id)
		if !ok || next.Engine != "https" || next.ActiveFeedID != probe.Feed || current != *probe || updated.filter.matches(current.Name) {
			delete(a.pendingProbes, id)
		}
	}
	a.probeLookup = updated
}

// A saved Xray document is content-addressed. Share its decoded node index
// across concurrent requests for that exact source and drop it on change.
type xrayProbeLookup struct {
	feed Feed
	url  string
	once sync.Once
	byID map[string]xrayNode
}

func (x *xrayProbeLookup) matches(cfg Config) bool {
	if cfg.Engine != "xray" || cfg.DelayTestURL != x.url || cfg.sourceID() != x.feed.ID {
		return false
	}
	feed, ok := cfg.feed(x.feed.ID)
	return ok && feed.Base64 == x.feed.Base64 && slices.Equal(feed.ExcludeKeywords, x.feed.ExcludeKeywords)
}

func (a *app) beginXrayProbe() *xrayProbeLookup {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.switching || a.closing || a.cfg.Engine != "xray" {
		return nil
	}
	if a.xrayProbes == nil || !a.xrayProbes.matches(a.cfg) {
		feed, ok := a.cfg.feed(a.cfg.sourceID())
		if !ok || !safeProfileID(feed.ID) || !safeProfileID(feed.Base64) {
			return nil
		}
		a.xrayProbes = &xrayProbeLookup{feed: feed, url: a.cfg.DelayTestURL}
	}
	return a.xrayProbes
}

func (a *app) xrayProbeNode(index *xrayProbeLookup, id string) (xrayNode, bool) {
	if index == nil || id == "" {
		return xrayNode{}, false
	}
	index.once.Do(func() {
		nodes := a.readXrayNodes(index.feed)
		index.byID = make(map[string]xrayNode, len(nodes))
		for _, node := range nodes {
			index.byID[node.ID] = node
		}
	})
	node, ok := index.byID[id]
	a.mu.Lock()
	defer a.mu.Unlock()
	if len(index.byID) == 0 && a.xrayProbes == index {
		// A temporarily unreadable file must not poison later retries.
		a.xrayProbes = nil
	}
	return node, ok && a.xrayProbes == index && !a.closing && !a.switching
}

// Only the most recent explicit request may publish a shared reading. Another
// window may still receive the result of its own request for an unchanged node.
func (a *app) beginHTTPSProbe(id string) *Profile {
	a.mu.Lock()
	defer a.mu.Unlock()
	index := a.probeNodesLocked()
	p, ok := index.profile(a.cfg.Profiles, id)
	if !ok || a.cfg.Engine != "https" || a.cfg.ActiveFeedID != p.Feed || index.filter.matches(p.Name) {
		return nil
	}
	if a.pendingProbes == nil {
		a.pendingProbes = make(map[string]*Profile)
	}
	a.pendingProbes[id] = &p
	return &p
}

func (a *app) finishHTTPSProbe(ctx context.Context, probe *Profile, result probeResult) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	newest := a.pendingProbes[probe.ID] == probe
	if newest {
		delete(a.pendingProbes, probe.ID)
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	if !newest {
		index := a.probeNodesLocked()
		current, ok := index.profile(a.cfg.Profiles, probe.ID)
		if !ok || a.cfg.Engine != "https" || a.cfg.ActiveFeedID != probe.Feed || current != *probe || index.filter.matches(current.Name) {
			return errors.New("线路已变化，请重新测速")
		}
		return nil
	}
	a.saveProbeLocked(probe.ID, result)
	return nil
}

// Only IDs are needed to coalesce repeated updates. A lagging client simply
// receives a fresh snapshot if its cursor is outside this bounded window.
type probeHistory struct {
	sequence uint64
	recent   [512]string
}

func (h *probeHistory) push(id string) {
	h.recent[h.sequence%uint64(len(h.recent))] = id
	h.sequence++
}

func (a *app) saveProbeLocked(id string, result probeResult) {
	if a.probes == nil {
		a.probes = make(map[string]probeResult)
	}
	a.probes[id] = result
	a.probeHistory.push(id)
}

func (a *app) probeSnapshotLocked(cursor string) (map[string]probeResult, bool) {
	h := &a.probeHistory
	if cursor != "" {
		since, err := strconv.ParseUint(cursor, 10, 64)
		if err == nil && since <= h.sequence && h.sequence-since <= uint64(len(h.recent)) {
			updates := make(map[string]probeResult)
			for i := since; i < h.sequence; i++ {
				id := h.recent[i%uint64(len(h.recent))]
				if id == "" {
					return maps.Clone(a.probes), false
				}
				updates[id] = a.probes[id]
			}
			return updates, true
		}
	}
	if a.probes == nil {
		return map[string]probeResult{}, false
	}
	return maps.Clone(a.probes), false
}
