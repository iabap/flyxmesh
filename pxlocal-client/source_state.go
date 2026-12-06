package main

type sourceState struct {
	ActiveNode      string            `json:"active_node,omitempty"`
	XrayActive      string            `json:"xray_active,omitempty"`
	GroupSelections map[string]string `json:"group_selections,omitempty"`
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
	c.SourceStates[c.ActiveFeedID] = sourceState{
		ActiveNode: c.Active, XrayActive: c.XrayActive, GroupSelections: c.XrayGroups,
	}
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
