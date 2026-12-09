package main

import (
	"context"
	"maps"
	"slices"
	"time"
)

const (
	trayNodeLimit   = 16
	trayNodeTimeout = 300 * time.Millisecond
)

type trayNode struct {
	label             string
	checked, disabled bool
	input             actionInput
}

type trayNodeMenu struct {
	title, action string
	items         []trayNode
}

func emptyTrayNodeMenu() trayNodeMenu {
	return trayNodeMenu{title: "切换节点", items: []trayNode{
		{label: "请打开主窗口切换节点", disabled: true},
	}}
}

func trayTUNState(engine string, elevated, switching bool) (label string, disabled bool) {
	switch {
	case !elevated:
		return "TUN 透明代理（需管理员权限）", true
	case !supportsTUN(engine):
		return "TUN 透明代理（仅 Mihomo/sing-box）", true
	default:
		return "TUN 透明代理", switching
	}
}

func trayMainGroup(mode string, proxies map[string]mihomoProxy) (string, mihomoProxy) {
	isSelector := func(p mihomoProxy) bool {
		return len(p.All) > 0 && policySelector(p.Type)
	}
	if mode == "global" && len(proxies["GLOBAL"].All) > 0 {
		return "GLOBAL", proxies["GLOBAL"]
	}
	best, rank := "", len(primaryGroupNames)+1
	for _, name := range slices.Sorted(maps.Keys(proxies)) {
		if candidate := primaryGroupRank(name); isSelector(proxies[name]) && candidate < rank {
			best, rank = name, candidate
		}
	}
	return best, proxies[best]
}

// Call on a worker because the Xray and controller snapshots may perform I/O.
func (a *app) trayNodes(ctx context.Context, cfg Config, run proxyEngine) trayNodeMenu {
	menu := trayNodeMenu{title: "切换节点"}
	sourceID := cfg.sourceID()
	add := func(label string, checked bool, input actionInput) {
		if checked {
			menu.title = "节点选择 · " + label
		}
		if len(menu.items) < trayNodeLimit {
			input.expectedEngine = cfg.Engine
			input.FeedID = &sourceID
			menu.items = append(menu.items, trayNode{label: label, checked: checked, input: input})
		}
	}
	switch cfg.Engine {
	case "https":
		menu.action = "select"
		for _, profile := range cfg.Profiles {
			if profile.Feed == sourceID && !cfg.profileExcluded(profile) {
				add(profile.Name, profile.ID == cfg.Active, actionInput{ID: profile.ID})
			}
		}
	case "xray":
		nodes := a.xrayNodes(cfg)
		active := selectedXrayNode(cfg.XrayActive, nodes)
		feed, _ := a.xrayRuleFeed(cfg)
		policy, _ := a.readXrayPolicy(cfg, feed, active, nodes)
		if group := policy.proxies[policy.main]; group.Type == "Selector" {
			menu.action = "xray-group-select"
			for _, member := range group.All {
				add(member, member == group.Now, actionInput{Group: policy.main, Name: member})
			}
		} else {
			menu.action = "xray-select"
			for _, node := range nodes {
				add(node.Name, node.ID == active.ID, actionInput{ID: node.ID})
			}
		}
	case "mihomo", "singbox":
		menu.action = "mihomo-select"
		var proxies map[string]mihomoProxy
		var err error
		runtime, ok := run.(*mihomoRuntime)
		if ok {
			ctx, cancel := context.WithTimeout(ctx, trayNodeTimeout)
			defer cancel()
			proxies, err = runtime.controller.proxies(ctx)
		} else {
			proxies, err = a.offlineClashProxies(cfg)
		}
		if err != nil {
			break
		}
		name, group := trayMainGroup(cfg.Mode, proxies)
		for _, member := range group.All {
			add(member, member == group.Now, actionInput{Group: name, Name: member, expectedRuntime: runtime})
		}
	}
	if len(menu.items) == 0 {
		return emptyTrayNodeMenu()
	}
	return menu
}
