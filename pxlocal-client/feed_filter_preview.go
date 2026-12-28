package main

import (
	"errors"
	"slices"
	"strings"
)

type feedNodeIndex struct {
	names   map[string]bool
	partial bool
	blocked string
}

// Read only locally saved node names. Never resolve a remote provider, contact the
// subscription origin, or apply the currently saved exclusion to the source list.
func (a *app) storedFeedNodes(cfg Config, feed Feed, patterns []string) feedNodeIndex {
	index := feedNodeIndex{names: make(map[string]bool)}
	add := func(name string) {
		if name != "" && !protectedProxyName(name) {
			index.names[name] = true
		}
	}
	for _, profile := range cfg.Profiles {
		if profile.Feed == feed.ID {
			add(profile.Name)
		}
	}
	feed.ExcludeKeywords = nil
	if feed.Base64 != "" {
		nodes := a.readXrayNodes(feed)
		if len(nodes) == 0 {
			index.partial = true
		}
		for _, node := range nodes {
			add(node.Name)
		}
	}
	for _, engine := range []string{"mihomo", "singbox"} {
		if feed.clashVersion(engine) == "" {
			continue
		}
		body, err := a.readClashFeed(engine, feed)
		if err != nil {
			index.partial = true
			continue
		}
		parse, filter := readMihomoYAML, filterMihomoNodes
		if engine == "singbox" {
			parse, filter = readSingboxJSON, filterSingboxNodes
		}
		config, err := parse(body)
		if err != nil {
			index.partial = true
			continue
		}
		appendEntries := func(raw any, key string) {
			entries, _ := raw.([]any)
			for _, entry := range entries {
				item, _ := entry.(map[string]any)
				kind := stringField(item, "type")
				if !subscriptionPolicyGroup(mihomoProxy{Type: kind}) && !clashDirect(kind) && !clashReject(kind) && !strings.EqualFold(kind, "dns") {
					add(stringField(item, key))
				}
			}
		}
		if engine == "mihomo" {
			appendEntries(config["proxies"], "name")
			providers, _ := config["proxy-providers"].(map[string]any)
			for _, raw := range providers {
				provider, _ := raw.(map[string]any)
				appendEntries(provider["payload"], "name")
				if stringField(provider, "type") == "http" {
					index.partial = true
				}
			}
		} else {
			appendEntries(config["outbounds"], "tag")
			appendEntries(config["endpoints"], "tag")
		}
		// filter mutates only this freshly decoded copy and performs the same
		// nested relay checks as the save path.
		if len(patterns) > 0 && index.blocked == "" {
			if _, err := filter(config, patterns); err != nil {
				index.blocked = displayError(err)
			}
		}
	}
	return index
}

type feedFilterPreview struct {
	Keywords         []string `json:"keywords"`
	Total            int      `json:"total"`
	Hidden           int      `json:"hidden"`
	Restored         int      `json:"restored"`
	HiddenExamples   []string `json:"hidden_examples"`
	RestoredExamples []string `json:"restored_examples"`
	Selected         string   `json:"selected,omitempty"`
	Partial          bool     `json:"partial,omitempty"`
	Blocked          string   `json:"blocked,omitempty"`
}

func (a *app) previewFeedFilter(id, text string) (feedFilterPreview, error) {
	cfg, _ := a.routing()
	feed, ok := cfg.feed(id)
	if !ok {
		return feedFilterPreview{}, errors.New("订阅已移除，请重新选择")
	}
	patterns, err := normalizeExcludeKeywords(splitExcludeKeywords(text))
	if err != nil {
		return feedFilterPreview{}, err
	}
	index := a.storedFeedNodes(cfg, feed, patterns)
	before, after := compileExcludeKeywords(feed.ExcludeKeywords), compileExcludeKeywords(patterns)
	var hidden, restored []string
	for name := range index.names {
		if after.matches(name) {
			hidden = append(hidden, name)
		} else if before.matches(name) {
			restored = append(restored, name)
		}
	}
	result := feedFilterPreview{
		Keywords: patterns, Total: len(index.names), Hidden: len(hidden), Restored: len(restored),
		Partial: index.partial, Blocked: index.blocked,
	}
	if id == cfg.sourceID() && len(hidden) != 0 {
		if name := a.savedSubscriptionNode(cfg); slices.Contains(hidden, name) {
			result.Selected = name
		}
	}
	// Bound the response even when the pattern matches a very large feed.
	slices.Sort(hidden)
	slices.Sort(restored)
	result.HiddenExamples = hidden[:min(5, len(hidden))]
	result.RestoredExamples = restored[:min(5, len(restored))]
	return result, nil
}
