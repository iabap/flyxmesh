package main

import (
	"context"
	"crypto/subtle"
	"embed"
	"encoding/json"
	"errors"
	"io/fs"
	"maps"
	"net/http"
	"os"
	"runtime"
	"slices"
	"strings"
)

//go:embed web/*
var webFiles embed.FS

type status struct {
	State             string                 `json:"state"`
	Running           bool                   `json:"running"`
	Elevated          bool                   `json:"elevated"`
	SystemProxyActive bool                   `json:"system_proxy_active"`
	TUNActive         bool                   `json:"tun_active"`
	Fault             string                 `json:"fault,omitempty"`
	PortConflict      bool                   `json:"port_conflict,omitempty"`
	Revision          uint64                 `json:"revision"`
	SiteChanging      bool                   `json:"site_changing,omitempty"`
	SiteRevision      uint64                 `json:"site_revision"`
	Probes            map[string]probeResult `json:"probes"`
	Traffic           *trafficRate           `json:"traffic,omitempty"`
}

func (a *app) statusLockedSnapshot() status {
	probes := make(map[string]probeResult, len(a.probes))
	for id, p := range a.probes {
		probes[id] = p
	}
	value := status{
		State: a.statusLocked(), Running: a.run != nil, Revision: a.revision,
		Elevated:          processElevated(),
		SystemProxyActive: systemProxySupported && a.run != nil && a.cfg.Settings.SystemProxy,
		SiteChanging:      a.siteChanging, SiteRevision: a.siteRevision, Probes: probes,
	}
	if a.fault != nil {
		value.Fault = a.fault.Error()
		var conflict *proxyPortConflict
		value.PortConflict = errors.As(a.fault, &conflict)
	}
	switch run := a.run.(type) {
	case *mihomoRuntime:
		value.TUNActive = run.tunActive
	case *xrayRuntime:
		value.Traffic = run.traffic.Load()
	case *proxyRuntime:
		value.Traffic = run.traffic.rate.Load()
	}
	return value
}

func (a *app) controlHandler(host, token string, quit func()) http.Handler {
	return a.controlHandlerWithMatrix(host, token, quit, a.matrixProbeEnv())
}

func (a *app) controlHandlerWithMatrix(host, token string, quit func(), env matrixProbeEnv) http.Handler {
	files, _ := fs.Sub(webFiles, "web")
	mux := http.NewServeMux()
	mux.Handle("GET /", http.FileServerFS(files))
	mux.HandleFunc("GET /popover", func(w http.ResponseWriter, r *http.Request) {
		http.ServeFileFS(w, r, files, "popover.html")
	})
	mux.HandleFunc("GET /api/state", func(w http.ResponseWriter, _ *http.Request) {
		value := struct {
			Config               Config                   `json:"config"`
			Status               status                   `json:"status"`
			Windows              bool                     `json:"windows"`
			Platform             string                   `json:"platform"`
			AppVersion           string                   `json:"app_version"`
			AppVariant           string                   `json:"app_variant"`
			SystemProxySupported bool                     `json:"system_proxy_supported"`
			LANIPs               []string                 `json:"lan_ips"`
			XrayNodes            []xrayNode               `json:"xray_nodes"`
			XrayActive           string                   `json:"xray_active"`
			XrayProxies          map[string]xrayProxyView `json:"xray_proxies"`
			XrayMainGroup        string                   `json:"xray_main_group,omitempty"`
			XrayGeoAssets        xrayGeoAssets            `json:"xray_geo_assets"`
			ClashProxies         map[string]mihomoProxy   `json:"clash_proxies,omitempty"`
			FilteredNodes        map[string]int           `json:"filtered_nodes"`
		}{Windows: windowsIntegration, Platform: runtime.GOOS, AppVersion: appVersion, AppVariant: appVariant, SystemProxySupported: systemProxySupported, LANIPs: []string{}}
		a.mu.Lock()
		value.Config, value.Status = a.cfg, a.statusLockedSnapshot()
		a.mu.Unlock()
		value.FilteredNodes = a.filteredNodeCounts(value.Config)
		value.Config.Profiles = slices.DeleteFunc(slices.Clone(value.Config.Profiles), value.Config.profileExcluded)
		if value.Config.AllowLAN {
			value.LANIPs = lanIPs()
		}
		value.XrayNodes = a.xrayNodes(value.Config)
		active := selectedXrayNode(value.Config.XrayActive, value.XrayNodes)
		value.XrayActive = active.ID
		value.XrayProxies = make(map[string]xrayProxyView)
		if value.Config.Engine == "xray" {
			feed, _ := a.xrayRuleFeed(value.Config)
			policy, _ := a.readXrayPolicy(value.Config, feed, active, value.XrayNodes)
			if len(policy.groups) != 0 {
				value.XrayProxies, value.XrayMainGroup = policy.proxies, policy.main
			}
		}
		if supportsTUN(value.Config.Engine) && !value.Status.Running {
			value.ClashProxies, _ = a.offlineClashProxies(value.Config)
		}
		_, value.XrayGeoAssets.Geosite, value.XrayGeoAssets.Geoip = a.xrayAssets()
		sendJSON(w, value)
	})
	mux.HandleFunc("GET /api/rules/feed", func(w http.ResponseWriter, r *http.Request) {
		result, err := a.feedRulesView(r.Context())
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		sendJSON(w, result)
	})
	mux.HandleFunc("GET /api/status", func(w http.ResponseWriter, _ *http.Request) {
		a.mu.Lock()
		value := struct {
			status
			LANIPs []string `json:"lan_ips"`
		}{status: a.statusLockedSnapshot(), LANIPs: []string{}}
		allowLAN := a.cfg.AllowLAN
		a.mu.Unlock()
		if allowLAN {
			value.LANIPs = lanIPs()
		}
		sendJSON(w, value)
	})
	mux.HandleFunc("POST /api/backup-export", func(w http.ResponseWriter, r *http.Request) {
		var input struct {
			IncludeSecrets bool `json:"include_secrets"`
		}
		if err := readJSON(r.Body, &input); err != nil {
			http.Error(w, "请求 JSON 无效或文件过大", http.StatusBadRequest)
			return
		}
		sendJSON(w, a.exportBackup(input.IncludeSecrets))
	})
	mux.HandleFunc("POST /api/backup-import", func(w http.ResponseWriter, r *http.Request) {
		var backup configBackup
		if err := readJSON(r.Body, &backup); err != nil {
			http.Error(w, "备份 JSON 无效或文件过大", http.StatusBadRequest)
			return
		}
		result, err := a.importBackup(backup)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		sendJSON(w, result)
	})
	mux.HandleFunc("GET /api/logs", func(w http.ResponseWriter, _ *http.Request) {
		sendJSON(w, a.logs.list())
	})
	mux.HandleFunc("POST /api/hotkeys", func(w http.ResponseWriter, r *http.Request) {
		var input HotkeySettings
		if err := readJSONLimit(r.Body, &input, 4096); err != nil {
			http.Error(w, "请求 JSON 无效或文件过大", http.StatusBadRequest)
			return
		}
		if err := a.storeHotkeys(input); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		sendJSON(w, true)
	})
	mux.HandleFunc("POST /api/node-matrix", func(w http.ResponseWriter, r *http.Request) {
		var input struct {
			Nodes []string `json:"nodes"`
		}
		if err := readJSONLimit(r.Body, &input, 16<<10); err != nil {
			http.Error(w, "请求 JSON 无效或文件过大", http.StatusBadRequest)
			return
		}
		result, err := a.probeNodeMatrix(r.Context(), input.Nodes, env)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		sendJSON(w, result)
	})
	mux.HandleFunc("POST /api/speedtest", func(w http.ResponseWriter, r *http.Request) {
		var input struct {
			ID string `json:"id"`
		}
		if err := readJSONLimit(r.Body, &input, 16<<10); err != nil {
			http.Error(w, "请求 JSON 无效或文件过大", http.StatusBadRequest)
			return
		}
		sendJSON(w, a.speedTest(r.Context(), input.ID, env))
	})
	mux.HandleFunc("POST /api/site-probe", func(w http.ResponseWriter, r *http.Request) {
		var input siteProbeInput
		if err := readJSONLimit(r.Body, &input, 16<<10); err != nil {
			http.Error(w, "请求 JSON 无效或文件过大", http.StatusBadRequest)
			return
		}
		result, err := a.probeSites(r.Context(), input)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		sendJSON(w, result)
	})
	mux.HandleFunc("POST /api/domain-trace", func(w http.ResponseWriter, r *http.Request) {
		var input struct {
			Target string `json:"target"`
		}
		if err := readJSONLimit(r.Body, &input, 16<<10); err != nil {
			http.Error(w, "请求 JSON 无效或文件过大", http.StatusBadRequest)
			return
		}
		result, err := a.traceDomain(r.Context(), input.Target)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		sendJSON(w, result)
	})
	mux.HandleFunc("GET /api/connections", func(w http.ResponseWriter, r *http.Request) {
		result, err := a.siteConnections(r.Context())
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		sendJSON(w, result)
	})
	mux.HandleFunc("POST /api/flush-dns", func(w http.ResponseWriter, r *http.Request) {
		result, err := a.mihomoAction(r.Context(), "flush-dns", actionInput{})
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		sendJSON(w, result)
	})
	mux.HandleFunc("GET /api/core-versions", func(w http.ResponseWriter, r *http.Request) {
		sendJSON(w, a.coreVersions(r.Context()))
	})
	mux.HandleFunc("POST /api/check-updates", func(w http.ResponseWriter, r *http.Request) {
		sendJSON(w, a.checkUpdates(r.Context()))
	})
	mux.HandleFunc("GET /api/update-progress", func(w http.ResponseWriter, _ *http.Request) {
		sendJSON(w, a.selfUpdateSnapshot())
	})
	mux.HandleFunc("POST /api/install-update", func(w http.ResponseWriter, _ *http.Request) {
		if err := a.startSelfUpdate(quit); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		sendJSON(w, a.selfUpdateSnapshot())
	})
	mux.HandleFunc("POST /api/open-release", func(w http.ResponseWriter, r *http.Request) {
		var input struct {
			ID string `json:"id"`
		}
		if err := readJSONLimit(r.Body, &input, 4096); err != nil {
			http.Error(w, "请求 JSON 无效或文件过大", http.StatusBadRequest)
			return
		}
		page := releasePage(input.ID)
		if page == "" {
			http.Error(w, "未知的发布页", http.StatusBadRequest)
			return
		}
		openBrowser(page)
		sendJSON(w, true)
	})
	mux.HandleFunc("GET /api/diagnostics", func(w http.ResponseWriter, r *http.Request) {
		a.mu.Lock()
		status, mode, engine := a.statusLocked(), a.cfg.Mode, a.cfg.Engine
		a.mu.Unlock()
		sendJSON(w, a.logs.diagnostics(status, mode, engine, a.coreVersions(r.Context())))
	})
	for _, path := range []string{"mihomo/proxies", "mihomo/overview", "mihomo/rules"} {
		mux.HandleFunc("GET /api/"+path, func(w http.ResponseWriter, r *http.Request) {
			result, err := a.mihomoAction(r.Context(), path, actionInput{})
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			sendJSON(w, result)
		})
	}
	mux.HandleFunc("POST /api/{action}", func(w http.ResponseWriter, r *http.Request) {
		var input actionInput
		action := r.PathValue("action")
		limit := int64(maxJSON)
		if action == "import-mihomo" || action == "import-singbox" || action == "import-xray" {
			// JSON escaping can expand control characters in the original YAML.
			limit = 2 * maxYAML
		}
		if err := readJSONLimit(r.Body, &input, limit); err != nil {
			http.Error(w, "请求 JSON 无效或文件过大", http.StatusBadRequest)
			return
		}
		if action == "action" {
			switch input.Action {
			case "interrupt-on-switch", "feed-filter", "toggle-feed-rule", "feed-dns":
				action = input.Action
			}
		}
		switch action {
		case "test", "xray-test":
			test := a.testNode
			if action == "xray-test" {
				test = a.testXray
			}
			result, err := test(r.Context(), input.ID)
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			sendJSON(w, result)
			return
		case "mihomo-select", "mihomo-delay", "connections-close":
			result, err := a.mihomoAction(r.Context(), action, input)
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			sendJSON(w, result)
			return
		case "custom-rules-import":
			result, err := a.importCustomRules(input.Text, input.Action)
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			sendJSON(w, result)
			return
		case "quit", "relaunch-admin":
			if action == "relaunch-admin" {
				if err := a.requestAdminRestart(); err != nil {
					http.Error(w, err.Error(), http.StatusBadRequest)
					return
				}
			}
			sendJSON(w, true)
			_ = http.NewResponseController(w).Flush()
			quit()
			return
		}
		if err := a.actionContext(r.Context(), action, input); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		sendJSON(w, true)
	})
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self'; font-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'")
		if r.Host != host || r.URL.IsAbs() {
			http.Error(w, "无效的控制页地址", http.StatusForbidden)
			return
		}
		if strings.HasPrefix(r.URL.Path, "/api/") && subtle.ConstantTimeCompare([]byte(r.Header.Get("X-PxLocal-Token")), []byte(token)) != 1 {
			http.Error(w, "请从 "+appName+" 程序或托盘重新打开控制页", http.StatusUnauthorized)
			return
		}
		mux.ServeHTTP(w, r)
	})
}

func sendJSON(w http.ResponseWriter, value any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	_ = json.NewEncoder(w).Encode(value)
}

type actionInput struct {
	expectedEngine  string
	expectedRuntime *mihomoRuntime

	ID           string       `json:"id"`
	FeedID       *string      `json:"feed_id,omitempty"`
	Engine       string       `json:"engine"`
	Kind         string       `json:"kind"`
	Name         string       `json:"name"`
	Group        string       `json:"group"`
	GroupTest    bool         `json:"group_test"`
	Enabled      bool         `json:"enabled"`
	Mode         string       `json:"mode"`
	Theme        string       `json:"theme"`
	Running      bool         `json:"running"`
	HTTPPort     int          `json:"http_port"`
	SOCKSPort    int          `json:"socks_port"`
	DefaultPorts bool         `json:"default_ports"`
	Settings     Settings     `json:"settings"`
	CustomRules  []CustomRule `json:"custom_rules"`
	RuleFallback string       `json:"rule_fallback"`
	Action       string       `json:"action"`
	Text         string       `json:"text"`
	Profile      Profile      `json:"profile"`
	Link         string       `json:"link"`
	URL          string       `json:"url"`
	Texts        []string     `json:"texts"`
}

func (a *app) action(action string, input actionInput) error {
	return a.actionContext(context.Background(), action, input)
}

func (a *app) actionContext(ctx context.Context, action string, input actionInput) error {
	switch action {
	case "run":
		return a.setRunning(input.Running)
	case "clear-logs":
		a.logs.clear()
		return nil
	case "subscribe", "sync", "import-flyx", "import-mihomo", "import-singbox", "import-xray":
		return a.importFeed(ctx, action, input)
	case "fallback":
		a.opMu.Lock()
		defer a.opMu.Unlock()
		if err := a.updateConfig(func(c *Config) error { c.Engine = "https"; return nil }); err != nil {
			return err
		}
		return a.changeRunning(true)
	case "delete-feed":
		a.opMu.Lock()
		defer a.opMu.Unlock()
		cfg, _ := a.routing()
		feed, _ := cfg.feed(input.ID)
		err := a.updateConfig(func(c *Config) error {
			if c.ActiveFeedID == input.ID {
				c.switchSource("")
			}
			delete(c.SourceStates, input.ID)
			c.Feeds = slices.DeleteFunc(c.Feeds, func(f Feed) bool { return f.ID == input.ID })
			c.Profiles = slices.DeleteFunc(c.Profiles, func(p Profile) bool { return p.Feed == input.ID })
			return nil
		})
		if err == nil && safeProfileID(feed.ID) {
			for ext, version := range map[string]string{".yaml": feed.YAML, ".json": feed.Singbox, ".txt": feed.Base64} {
				if safeProfileID(version) {
					_ = os.Remove(a.cachePath(feed.ID, version, ext))
				}
			}
		}
		return err
	}
	return a.update(func(c *Config) error {
		if input.expectedEngine != "" && c.Engine != input.expectedEngine {
			return errors.New("代理内核已切换，请重新打开托盘菜单")
		}
		if input.FeedID != nil && *input.FeedID != c.ActiveFeedID {
			return errors.New("节点来源已切换，请重新选择节点")
		}
		switch action {
		case "mode":
			c.Mode = input.Mode
		case "engine":
			c.Engine = input.Engine
		case "active-feed", "mihomo-feed", "singbox-feed":
			if input.ID != "" {
				feed, ok := c.feed(input.ID)
				if !ok {
					return errors.New("未找到订阅")
				}
				if action != "active-feed" {
					engine := strings.TrimSuffix(action, "-feed")
					if feed.clashVersion(engine) == "" {
						return errors.New("此订阅没有 " + engineName(engine) + " 配置")
					}
				}
			}
			c.switchSource(input.ID)
		case "xray-select":
			return a.selectXrayNode(c, input.ID)
		case "xray-group-select":
			return a.selectXrayGroup(c, input.Group, input.Name)
		case "feed-auto":
			feed, ok := c.feed(input.ID)
			if !ok || feed.URL == "" {
				return errors.New("此订阅没有在线同步链接")
			}
			feed.AutoSync = input.Enabled
			c.storeFeed(feed)
		case "theme":
			if input.Theme != "light" && input.Theme != "dark" {
				return errors.New("无效的界面主题")
			}
			c.Theme = input.Theme
		case "ports":
			if input.DefaultPorts {
				preset := defaults()
				input.HTTPPort, input.SOCKSPort = preset.HTTPPort, preset.SOCKSPort
			}
			c.HTTPPort, c.SOCKSPort = input.HTTPPort, input.SOCKSPort
		case "allow-lan":
			c.AllowLAN = input.Enabled
		case "system-proxy":
			if !systemProxySupported {
				return errors.New("当前平台不支持系统代理")
			}
			c.Settings.SystemProxy = input.Enabled
		case "settings":
			input.Settings.Hotkeys = c.Settings.Hotkeys
			if !windowsIntegration && (c.Settings.EnvVars != input.Settings.EnvVars || c.Settings.AutoStart != input.Settings.AutoStart) {
				return errors.New("用户环境变量与开机自启仅支持 Windows")
			}
			if !systemProxySupported && c.Settings.SystemProxy != input.Settings.SystemProxy {
				return errors.New("当前平台不支持系统代理")
			}
			c.Settings = input.Settings
		case "proxy-bypass":
			c.Settings.ProxyBypass = input.Text
		case "delay-test-url":
			c.DelayTestURL = input.URL
		case "auto-failover":
			c.AutoFailover = input.Enabled
		case "interrupt-on-switch":
			c.InterruptOnSwitch = input.Enabled
		case "feed-dns":
			if !supportsTUN(c.Engine) {
				return errors.New("使用订阅 DNS 需要 Mihomo 或 sing-box")
			}
			feed := c.clashFeed(c.Engine)
			if feed.ID == "" || feed.ID != input.ID {
				return errors.New("当前订阅已变更，请重新选择")
			}
			feed.UseSubscriptionDNS = input.Enabled
			c.storeFeed(feed)
		case "feed-filter":
			feed, ok := c.feed(input.ID)
			if !ok {
				return errors.New("未找到订阅")
			}
			patterns := input.Texts
			if patterns == nil {
				patterns = splitExcludeKeywords(input.Text)
			}
			feed.ExcludeKeywords = patterns
			c.storeFeed(feed)
		case "toggle-feed-rule":
			feed, ok := c.feed(c.sourceID())
			if !ok {
				return errors.New("未找到订阅")
			}
			key, err := parseFeedRuleKey(input.ID)
			if err != nil {
				return err
			}
			matches := func(value string) bool { return value == key }
			c.DisabledFeedRules = slices.DeleteFunc(slices.Clone(c.DisabledFeedRules), matches)
			keys := slices.DeleteFunc(slices.Clone(feed.DisabledFeedRules), matches)
			if !input.Enabled {
				keys = append(keys, key)
			}
			feed.DisabledFeedRules = keys
			c.storeFeed(feed)
		case "custom-rules":
			c.CustomRules = input.CustomRules
		case "rule-fallback":
			c.RuleFallback = input.RuleFallback
		case "select":
			p, ok := c.profile(input.ID)
			if !ok || c.profileExcluded(p) {
				return errors.New("未找到节点")
			}
			c.switchSource(p.Feed)
			c.Active = input.ID
		case "save-profile":
			p := input.Profile
			if p.ID == "" {
				p.ID, p.Source, p.Feed = uniqueID(), "manual", ""
				c.Profiles = append(c.Profiles, p)
				break
			}
			i := slices.IndexFunc(c.Profiles, func(p Profile) bool { return p.ID == input.Profile.ID })
			if i < 0 {
				return errors.New("未找到节点")
			}
			previous := c.Profiles[i]
			p.Source, p.Feed = previous.Source, previous.Feed
			p.Protocol, p.LineType = previous.Protocol, previous.LineType
			c.Profiles[i] = p
		case "copy-profile":
			p, ok := c.profile(input.ID)
			if !ok {
				return errors.New("未找到节点")
			}
			p.ID, p.Name, p.Source, p.Feed = uniqueID(), p.Name+" · 副本", "manual", ""
			c.Profiles = append(c.Profiles, p)
		case "delete-profile":
			c.Profiles = slices.DeleteFunc(c.Profiles, func(p Profile) bool { return p.ID == input.ID })
		default:
			return errors.New("未知操作")
		}
		return nil
	})
}

func (a *app) mihomoAction(ctx context.Context, action string, input actionInput) (any, error) {
	if action == "mihomo-select" {
		a.opMu.Lock()
		defer a.opMu.Unlock()
	}
	a.mu.Lock()
	run, ok := a.run.(*mihomoRuntime)
	cfg, switching := a.cfg, a.switching
	a.mu.Unlock()
	if switching {
		return nil, errors.New("代理内核切换中")
	}
	if input.expectedRuntime != nil && input.expectedRuntime != run {
		return nil, errors.New("代理内核已重新加载，请重新打开托盘菜单")
	}
	if action == "mihomo-select" {
		return true, a.selectClashGroup(ctx, cfg, run, input)
	}
	if action == "flush-dns" && (!ok || !supportsTUN(cfg.Engine)) {
		return nil, errors.New("清理 DNS 缓存需要运行中的 Mihomo 或 sing-box 内核")
	}
	if !ok {
		if action == "mihomo/proxies" && (cfg.Engine == "mihomo" || cfg.Engine == "singbox") {
			return a.offlineClashProxies(cfg)
		}
		if action == "connections-close" {
			return nil, errors.New("断开连接需要运行中的 Mihomo 或 sing-box 内核")
		}
		return nil, errors.New("请先启动 " + engineName(cfg.Engine) + " 内核")
	}
	if run.ctx != nil {
		var cancel context.CancelFunc
		ctx, cancel = context.WithCancel(ctx)
		stop := context.AfterFunc(run.ctx, cancel)
		defer cancel()
		defer stop()
	}
	switch action {
	case "mihomo/proxies":
		return run.controller.proxies(ctx)
	case "mihomo/overview":
		return run.overview(ctx)
	case "mihomo/rules":
		return run.controller.rules(ctx)
	case "mihomo-delay":
		return run.controller.delay(ctx, input.Name, input.GroupTest, cfg.DelayTestURL)
	case "flush-dns":
		return run.controller.flushDNS(ctx)
	case "connections-close":
		if input.ID == "" {
			return true, run.controller.closeAllConnections(ctx)
		}
		return true, run.controller.closeConnection(ctx, input.ID)
	}
	return nil, errors.New("未知的 Mihomo 操作")
}

// selectClashGroup requires opMu to keep the running selector and saved source
// preferences in sync while other actions update the configuration.
func (a *app) selectClashGroup(ctx context.Context, c Config, run *mihomoRuntime, input actionInput) error {
	if !supportsTUN(c.Engine) || input.expectedEngine != "" && input.expectedEngine != c.Engine {
		return errors.New("请先切换至 Mihomo 或 sing-box 内核")
	}
	if input.FeedID != nil && *input.FeedID != c.ActiveFeedID {
		return errors.New("节点来源已切换，请重新选择节点")
	}
	if !validPolicyName(input.Group) || !validPolicyName(input.Name) {
		return errors.New("策略组或成员名称无效")
	}
	var proxies map[string]mihomoProxy
	var err error
	if run == nil {
		proxies, err = a.offlineClashProxies(c)
	} else {
		proxies, err = run.controller.proxies(ctx)
	}
	if err != nil {
		return err
	}
	group := proxies[input.Group]
	if !policySelector(group.Type) || !slices.Contains(group.All, input.Name) {
		return errors.New("未找到可手动切换的策略组或成员")
	}
	changed := run != nil && group.Now != input.Name
	if !changed && c.XrayGroups[input.Group] == input.Name {
		return nil
	}
	c.SourceStates = maps.Clone(c.SourceStates)
	c.migrateSources("")
	c.setGroupSelection(input.Group, input.Name)
	c.rememberSource()
	if changed {
		a.beginSiteRouteChange()
		defer a.endSiteRouteChange()
	}
	rollback := func(err error) error {
		if changed && group.Now != "" {
			return errors.Join(err, run.controller.selectProxy(context.Background(), input.Group, group.Now))
		}
		return err
	}
	if changed {
		if err := run.controller.selectProxy(ctx, input.Group, input.Name); err != nil {
			return rollback(err)
		}
	}
	if err := writeJSON(a.path, c); err != nil {
		return rollback(errors.New("保存配置失败"))
	}
	a.mu.Lock()
	a.cfg = c
	a.advanceRevisionLocked()
	a.mu.Unlock()
	if changed && c.InterruptOnSwitch {
		a.interruptConnections(ctx, run)
	}
	return nil
}
