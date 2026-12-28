package main

import (
	"maps"
	"slices"
)

type sourceState struct {
	ActiveNode      string              `json:"active_node,omitempty"`
	XrayActive      string              `json:"xray_active,omitempty"`
	GroupSelections map[string]string   `json:"group_selections,omitempty"`
	Favorites       map[string][]string `json:"favorites,omitempty"`
}

// A node can appear in several groups. Store it once per engine and source,
// copying both levels because running readers may still hold the old snapshot.
func (s *sourceState) setFavorite(engine, id string, enabled bool) {
	ids := s.Favorites[engine]
	if slices.Contains(ids, id) == enabled {
		return
	}
	s.Favorites = maps.Clone(s.Favorites)
	if s.Favorites == nil {
		s.Favorites = make(map[string][]string)
	}
	if enabled {
		s.Favorites[engine] = append(slices.Clone(ids), id)
	} else if len(ids) == 1 {
		delete(s.Favorites, engine)
	} else {
		s.Favorites[engine] = slices.DeleteFunc(slices.Clone(ids), func(value string) bool { return value == id })
	}
}

// When usernames rotate, an endpoint must be unique in both snapshots and
// its previous ID must not still exist. A shared address alone isn't enough.
func (s *sourceState) inheritHTTPSNodes(previous []Profile, old map[string]int, incoming []Profile, seen map[string]bool) {
	type endpoint struct {
		name, host, sni string
		port            int
	}
	key := func(p Profile) endpoint { return endpoint{p.Name, p.Host, p.SNI, p.Port} }
	const ambiguous = -1
	origins := make(map[endpoint]int, len(old))
	for _, i := range old {
		k := key(previous[i])
		if _, exists := origins[k]; exists {
			origins[k] = ambiguous
		} else {
			origins[k] = i
		}
	}
	targets := make(map[int]int)
	for i, p := range incoming {
		j, ok := origins[key(p)]
		if !ok || j == ambiguous || seen[previous[j].ID] {
			continue
		}
		if _, exists := targets[j]; exists {
			targets[j] = ambiguous
		} else {
			targets[j] = i
		}
	}
	for j, i := range targets {
		if i == ambiguous {
			continue
		}
		incoming[i].IP = previous[j].IP
		if s.ActiveNode == previous[j].ID {
			s.ActiveNode = incoming[i].ID
		}
	}
	if ids := s.Favorites["https"]; len(ids) > 0 {
		next := make([]string, 0, len(ids))
		unique := make(map[string]bool, len(ids))
		for _, id := range ids {
			if j, ok := old[id]; ok {
				if i, found := targets[j]; found && i != ambiguous {
					id = incoming[i].ID
				}
			}
			if !unique[id] {
				next = append(next, id)
				unique[id] = true
			}
		}
		s.Favorites = maps.Clone(s.Favorites)
		s.Favorites["https"] = next
	}
}

func (c Config) sourceID() string {
	if c.SourceStates != nil || c.ActiveFeedID != "" {
		return c.ActiveFeedID
	}
	return c.legacySourceID("")
}

func (c Config) legacySourceID(xrayFeedID string) string {
	if c.Engine == "xray" && xrayFeedID != "" {
		return xrayFeedID
	}
	if p, ok := c.profile(c.Active); ok && (c.Engine == "https" || p.Feed != "") {
		return p.Feed
	}
	switch c.Engine {
	case "mihomo", "singbox":
		id := c.MihomoFeed
		if c.Engine == "singbox" {
			id = c.SingboxFeed
		}
		if feed, ok := c.feed(id); ok && feed.clashVersion(c.Engine) != "" {
			return id
		}
		for _, feed := range c.Feeds {
			if feed.clashVersion(c.Engine) != "" {
				return feed.ID
			}
		}
	case "xray":
		for _, feed := range c.Feeds {
			if feed.Base64 != "" {
				return feed.ID
			}
		}
		for _, feed := range c.Feeds {
			if feed.YAML != "" {
				return feed.ID
			}
		}
	}
	return ""
}

func (c *Config) migrateSources(xrayFeedID string) {
	if c.SourceStates != nil {
		return
	}
	id := c.ActiveFeedID
	if id == "" {
		id = c.legacySourceID(xrayFeedID)
	}
	c.ActiveFeedID = id
	c.SourceStates = make(map[string]sourceState)
	if p, ok := c.profile(c.Active); ok {
		c.SourceStates[p.Feed] = sourceState{ActiveNode: p.ID}
	}
	if xrayFeedID == "" {
		xrayFeedID = id
	}
	xrayState := c.SourceStates[xrayFeedID]
	xrayState.XrayActive, xrayState.GroupSelections = c.XrayActive, c.XrayGroups
	c.SourceStates[xrayFeedID] = xrayState
	c.restoreSource(id)
	c.selectAvailable()
	c.rememberSource()
}

// The existing runtime fields mirror the active source. Snapshots share these
// maps until a configuration transaction replaces a selection.
func (c *Config) rememberSource() {
	state := c.SourceStates[c.ActiveFeedID]
	state.ActiveNode, state.XrayActive, state.GroupSelections = c.Active, c.XrayActive, c.XrayGroups
	c.SourceStates[c.ActiveFeedID] = state
}

func (c *Config) restoreSource(id string) {
	state := c.SourceStates[id]
	c.ActiveFeedID = id
	c.Active, c.XrayActive, c.XrayGroups = state.ActiveNode, state.XrayActive, state.GroupSelections
}

func (c *Config) switchSource(id string) {
	if id != c.ActiveFeedID {
		c.rememberSource()
		c.restoreSource(id)
		c.selectAvailable()
	}
}

func (c *Config) setGroupSelection(group, member string) {
	selections := make(map[string]string, len(c.XrayGroups)+1)
	for name, value := range c.XrayGroups {
		selections[name] = value
	}
	selections[group] = member
	c.XrayGroups = selections
}
