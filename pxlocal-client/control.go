package main

import (
	"context"
	"crypto/subtle"
	"embed"
	"encoding/json"
	"errors"
	"io/fs"
	"net/http"
	"os"
	"slices"
	"strings"
)

//go:embed web/*
var webFiles embed.FS

type status struct {
	State    string                 `json:"state"`
	Running  bool                   `json:"running"`
	Fault    string                 `json:"fault,omitempty"`
	Revision uint64                 `json:"revision"`
	Probes   map[string]probeResult `json:"probes"`
}

func (a *app) statusLockedSnapshot() status {
	probes := make(map[string]probeResult, len(a.probes))
	for id, p := range a.probes {
		probes[id] = p
	}
	return status{a.statusLocked(), a.run != nil, a.fault, a.revision, probes}
}

func (a *app) controlHandler(host, token string, quit func()) http.Handler {
	files, _ := fs.Sub(webFiles, "web")
	mux := http.NewServeMux()
	mux.Handle("GET /", http.FileServerFS(files))
	mux.HandleFunc("GET /api/state", func(w http.ResponseWriter, _ *http.Request) {
		a.mu.Lock()
		value := struct {
			Config     Config     `json:"config"`
			Status     status     `json:"status"`
			Windows    bool       `json:"windows"`
			XrayNodes  []xrayNode `json:"xray_nodes"`
			XrayActive string     `json:"xray_active"`
			RuleFeeds  []string   `json:"rule_feeds"`
		}{Config: a.cfg, Status: a.statusLockedSnapshot(), Windows: windowsIntegration}
		value.XrayNodes = a.xrayNodes(value.Config)
		if value.Config.Engine == "https" || value.Config.Engine == "xray" {
			value.RuleFeeds = a.clashRuleFeeds(value.Config)
		}
		a.mu.Unlock()
		value.XrayActive = selectedXrayNode(value.Config.XrayActive, value.XrayNodes).ID
		sendJSON(w, value)
	})
	mux.HandleFunc("GET /api/status", func(w http.ResponseWriter, _ *http.Request) {
		a.mu.Lock()
		value := a.statusLockedSnapshot()
		a.mu.Unlock()
		sendJSON(w, value)
	})
	mux.HandleFunc("GET /api/logs", func(w http.ResponseWriter, _ *http.Request) {
		sendJSON(w, a.logs.list())
	})
	mux.HandleFunc("GET /api/diagnostics", func(w http.ResponseWriter, _ *http.Request) {
		a.mu.Lock()
		status, mode, engine := a.statusLocked(), a.cfg.Mode, a.cfg.Engine
		a.mu.Unlock()
		sendJSON(w, a.logs.diagnostics(status, mode, engine))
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
		case "mihomo-select", "mihomo-delay":
			result, err := a.mihomoAction(r.Context(), action, input)
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			sendJSON(w, result)
			return
		case "import-feed-rules":
			result, err := a.importFeedRules(input.ID)
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			sendJSON(w, result)
			return
		case "quit":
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
		w.Header().Set("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'")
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
	ID        string   `json:"id"`
	Engine    string   `json:"engine"`
	Kind      string   `json:"kind"`
	Name      string   `json:"name"`
	Group     string   `json:"group"`
	GroupTest bool     `json:"group_test"`
	Enabled   bool     `json:"enabled"`
	Mode      string   `json:"mode"`
	Theme     string   `json:"theme"`
	Running   bool     `json:"running"`
	HTTPPort  int      `json:"http_port"`
	SOCKSPort int      `json:"socks_port"`
	Settings  Settings `json:"settings"`
	Rules     RuleText `json:"rules"`
	Profile   Profile  `json:"profile"`
	Link      string   `json:"link"`
	Texts     []string `json:"texts"`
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
		if err := a.action("engine", actionInput{Engine: "https"}); err != nil {
			return err
		}
		return a.setRunning(true)
	case "delete-feed":
		a.mu.Lock()
		defer a.mu.Unlock()
		feed, _ := a.cfg.feed(input.ID)
		err := a.updateLocked(func(c *Config) error {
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
		switch action {
		case "mode":
			c.Mode = input.Mode
		case "engine":
			c.Engine = input.Engine
		case "mihomo-feed", "singbox-feed":
			engine := strings.TrimSuffix(action, "-feed")
			if feed, ok := c.feed(input.ID); !ok || feed.clashVersion(engine) == "" {
				return errors.New("此订阅没有 " + engineName(engine) + " 配置")
			}
			if engine == "mihomo" {
				c.MihomoFeed = input.ID
			} else {
				c.SingboxFeed = input.ID
			}
		case "xray-select":
			if input.ID == "" || selectedXrayNode(input.ID, a.xrayNodes(*c)).ID != input.ID {
				return errors.New("未找到 Xray 节点")
			}
			c.XrayActive = input.ID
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
			c.HTTPPort, c.SOCKSPort = input.HTTPPort, input.SOCKSPort
		case "settings":
			if !windowsIntegration {
				return errors.New("系统集成仅支持 Windows")
			}
			c.Settings = input.Settings
		case "rules":
			c.Rules = input.Rules
		case "recommend":
			c.Rules = RuleText{Proxy: recommendedRules}
		case "select":
			if _, ok := c.profile(input.ID); !ok {
				return errors.New("未找到节点")
			}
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
	a.mu.Lock()
	run, ok := a.run.(*mihomoRuntime)
	if !ok {
		defer a.mu.Unlock()
		if action == "mihomo/proxies" && (a.cfg.Engine == "mihomo" || a.cfg.Engine == "singbox") {
			return a.offlineClashProxies(a.cfg)
		}
		return nil, errors.New("请先启动 " + engineName(a.cfg.Engine) + " 内核")
	}
	a.mu.Unlock()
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
	case "mihomo-select":
		return true, run.controller.selectProxy(ctx, input.Group, input.Name)
	case "mihomo-delay":
		return run.controller.delay(ctx, input.Name, input.GroupTest)
	}
	return nil, errors.New("未知的 Mihomo 操作")
}
