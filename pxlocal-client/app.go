package main

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"net"
	"net/http"
	"runtime"
	"slices"
	"sync"
	"time"
)

var processElevated = isElevated

func supportsTUN(engine string) bool {
	return engine == "mihomo" || engine == "singbox"
}

func effectiveTUN(cfg Config) bool {
	return cfg.Settings.TUN && supportsTUN(cfg.Engine) && processElevated()
}

type probeResult struct {
	At        time.Time `json:"at"`
	LatencyMS int64     `json:"latency_ms"`
	Error     string    `json:"error,omitempty"`
}

type app struct {
	// Operations that need both locks take opMu before mu.
	opMu          sync.Mutex
	mu            sync.Mutex
	cfg           Config
	rules         rules
	revision      uint64
	feedRevision  uint64 // Failed attempts change feed notices, never routing or probe validity.
	probes        map[string]probeResult
	probeLookup   *probeLookup
	xrayProbes    *xrayProbeLookup
	probeHistory  probeHistory
	pendingProbes map[string]*Profile
	run           proxyEngine
	runSince      time.Time
	lastUsage     *sessionUsage
	closing       bool
	switching     bool
	fault         error
	logs          logBuffer

	failoverCancel      context.CancelFunc
	failoverDone        chan struct{}
	failoverProbeCancel context.CancelFunc

	siteCtx      context.Context
	siteCancel   context.CancelFunc
	siteChanging bool
	siteRevision uint64
	siteSlots    chan struct{}

	hotkeyMu     sync.Mutex
	hotkeyReload func(HotkeySettings, bool) error

	syncMu  sync.Mutex
	syncing map[string]*feedSync

	coreVersionMu    sync.Mutex
	coreVersionCache map[string]coreVersionEntry

	updateMu    sync.Mutex
	updateState selfUpdateStatus
	updateJob   *selfUpdateJob

	controlPort int
	path        string
	platform    platform
}

type proxyEngine interface {
	close()
	setMode(string) error
}

type proxyRuntime struct {
	cancel       context.CancelFunc
	http         *http.Server
	httpListener net.Listener
	socks        net.Listener
	traffic      proxyTraffic
	mu           sync.Mutex
	conns        map[net.Conn]struct{}
	generation   uint64
	stopped      bool
}

func (run *proxyRuntime) close() {
	run.cancel()
	_ = run.http.Close()
	_ = run.httpListener.Close()
	_ = run.socks.Close()
	run.mu.Lock()
	run.stopped = true
	run.mu.Unlock()
	run.closeAllConnections()
}

func (*proxyRuntime) setMode(string) error { return nil }

func (a *app) routing() (Config, rules) {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.cfg, a.rules
}

func (a *app) statusLocked() string {
	if a.switching {
		return "switching"
	}
	if a.fault != nil {
		return "error"
	}
	if a.run != nil {
		return "running"
	}
	return "stopped"
}

func measuredProbe(elapsed time.Duration, err error) probeResult {
	result := probeResult{At: time.Now(), LatencyMS: max(1, elapsed.Milliseconds())}
	if err != nil {
		result.Error = displayError(err)
	}
	return result
}

func (a *app) recordProbe(p Profile, elapsed time.Duration, err error) probeResult {
	result := measuredProbe(elapsed, err)
	a.mu.Lock()
	defer a.mu.Unlock()
	if current, exists := a.probeNodesLocked().profile(a.cfg.Profiles, p.ID); exists && current == p {
		a.saveProbeLocked(p.ID, result)
	}
	return result
}

func (a *app) testNode(ctx context.Context, id string) (probeResult, error) {
	p := a.beginHTTPSProbe(id)
	if p == nil {
		return probeResult{}, errors.New("未找到节点")
	}
	probeCtx, cancel := context.WithTimeout(ctx, connectTimeout)
	defer cancel()
	elapsed, err := measureHTTPS(probeCtx, *p)
	result := measuredProbe(elapsed, err)
	if finishErr := a.finishHTTPSProbe(ctx, p, result); finishErr != nil {
		return probeResult{}, finishErr
	}
	if err != nil {
		a.logs.add("ERROR", "", result.Error)
	} else {
		a.logs.add("PROXY", "", "节点 TLS 与 CONNECT 测试成功")
	}
	return result, nil
}

func measureHTTPS(ctx context.Context, p Profile) (time.Duration, error) {
	conn, elapsed, err := upstreamConnect(ctx, p, "example.com:443")
	if conn != nil {
		conn.Close()
	}
	return elapsed, err
}

func (a *app) update(edit func(*Config) error) error {
	a.opMu.Lock()
	defer a.opMu.Unlock()
	return a.updateConfig(edit)
}

// updateConfig requires opMu.
func (a *app) updateConfig(edit func(*Config) error) error {
	return a.applyConfig(edit, true)
}

// prepareConfig works on an isolated copy and never changes the running proxy.
// Backup preview and commit use the same normalization and validation.
func (a *app) prepareConfig(old Config, edit func(*Config) error) (Config, error) {
	next := old
	next.Profiles = slices.Clone(next.Profiles)
	next.Feeds = slices.Clone(next.Feeds)
	next.CustomRules = slices.Clone(next.CustomRules)
	next.SourceStates = maps.Clone(next.SourceStates)
	next.migrateSources("")
	if err := edit(&next); err != nil {
		return Config{}, err
	}
	if err := next.validate(); err != nil {
		return Config{}, err
	}
	a.migrateSingboxRuleKeys(&next)
	for _, feed := range next.Feeds {
		if len(feed.ExcludeKeywords) == 0 {
			continue
		}
		prev, _ := old.feed(feed.ID)
		for _, engine := range []string{"mihomo", "singbox"} {
			version := feed.clashVersion(engine)
			if version == "" || version == prev.clashVersion(engine) && slices.Equal(feed.ExcludeKeywords, prev.ExcludeKeywords) {
				continue
			}
			if _, err := a.filteredClashConfig(engine, feed); err != nil {
				return Config{}, err
			}
		}
	}
	if feed, ok := next.feed(next.sourceID()); ok && len(feed.ExcludeKeywords) != 0 {
		next.XrayActive = selectedXrayNode(next.XrayActive, a.xrayNodes(next)).ID
		next.rememberSource()
	}
	if next.HTTPPort == a.controlPort || next.SOCKSPort == a.controlPort {
		return Config{}, errors.New("该端口已用于当前本地控制页")
	}
	return next, nil
}

// applyConfig requires opMu. A stopped restore can save the preferred core
// before its binary and subscriptions are available.
func (a *app) applyConfig(edit func(*Config) error, checkStoppedCore bool) error {
	a.mu.Lock()
	old, run, closing := a.cfg, a.run, a.closing
	a.mu.Unlock()
	if closing {
		return fmt.Errorf("%s 正在退出", appName)
	}
	next, err := a.prepareConfig(old, edit)
	if err != nil {
		return err
	}
	if next.Settings.TUN && !old.Settings.TUN {
		if !processElevated() {
			if runtime.GOOS == "darwin" {
				return fmt.Errorf("TUN 模式需要管理员权限: %w", relaunchElevated())
			}
			return errors.New("TUN 模式需要管理员权限，请先点击「以管理员身份重启」")
		}
		if !supportsTUN(next.Engine) {
			return errors.New("TUN 模式仅支持 Mihomo 或 sing-box 内核，请先切换内核")
		}
		if old.Settings.SystemProxy {
			next.Settings.SystemProxy = false
		}
	}
	compiled := a.compileEffectiveRules(next)
	if run != nil && (next.HTTPPort != old.HTTPPort || next.SOCKSPort != old.SOCKSPort) {
		return errors.New("请先停止代理再修改监听端口")
	}
	restart := run != nil && a.engineNeedsRestart(old, next)
	if run != nil && old.sourceID() != next.sourceID() && supportsTUN(next.Engine) && next.clashFeed(next.Engine).ID == "" {
		return errors.New("此来源没有 " + engineName(next.Engine) + " 配置，请先停止代理再切换来源")
	}
	if next.Engine != "https" && (restart || checkStoppedCore && next.Engine != old.Engine) {
		if _, err := a.coreBinary(next.Engine); err != nil {
			return err
		}
	}
	modeChanged := run != nil && !restart && next.Mode != old.Mode
	rulesChanged := !slices.Equal(old.CustomRules, next.CustomRules) || old.RuleFallback != next.RuleFallback ||
		!slices.Equal(old.DisabledFeedRules, next.DisabledFeedRules) ||
		a.activeRuleFeedSignature(old) != a.activeRuleFeedSignature(next)
	oldNode, _ := old.profile(old.Active)
	nextNode, _ := next.profile(next.Active)
	if run != nil && (restart || modeChanged || rulesChanged || oldNode != nextNode) {
		a.beginSiteRouteChange()
		defer a.endSiteRouteChange()
	}
	rollback := func() error {
		if !restart && (!modeChanged || run.setMode(old.Mode) == nil) {
			return nil
		}
		return a.restoreEngine(old, run)
	}
	if restart {
		a.detachRuntime()
		run.close()
		run, err = a.startEngine(next)
		if err != nil {
			return errors.Join(err, rollback())
		}
	} else if modeChanged {
		if err := run.setMode(next.Mode); err != nil {
			// A timed-out PATCH may already have taken effect.
			return errors.Join(err, rollback())
		}
	}
	if err := writeJSON(a.path, next); err != nil {
		return errors.Join(errors.New("保存配置失败"), rollback())
	}
	if err := a.applySettings(old.Settings, next, run != nil); err != nil {
		settingsErr := a.applySettings(next.Settings, old, run != nil)
		configErr := writeJSON(a.path, old)
		runErr := rollback()
		if settingsErr != nil || configErr != nil {
			a.mu.Lock()
			a.fault = errors.New("系统代理设置恢复失败，请查看 proxy-backup.json")
			a.mu.Unlock()
		}
		return errors.Join(err, settingsErr, configErr, runErr)
	}
	engineChanged := next.Engine != old.Engine
	a.mu.Lock()
	a.refreshProbeLookupLocked(next)
	if restart {
		a.runSince = time.Now()
		a.lastUsage = nil
	}
	a.cfg, a.rules, a.run, a.switching = next, compiled, run, false
	var conflict *proxyPortConflict
	if restart || engineChanged || errors.As(a.fault, &conflict) && conflict.port != next.HTTPPort && conflict.port != next.SOCKSPort {
		a.fault = nil
	}
	a.advanceRevisionLocked()
	a.mu.Unlock()
	if run != nil && !restart && next.InterruptOnSwitch &&
		(modeChanged || old.sourceID() != next.sourceID() || oldNode != nextNode) {
		a.interruptConnections(context.Background(), run)
	}
	if engineChanged {
		a.logs.add("INFO", "", "已切换到 "+engineName(next.Engine)+" 内核")
	} else if restart {
		a.logs.add("INFO", "", "已重新加载 "+engineName(next.Engine)+" 配置")
	}
	return nil
}

func (a *app) detachRuntime() proxyEngine {
	a.mu.Lock()
	defer a.mu.Unlock()
	run := a.run
	if run != nil {
		a.lastUsage = runtimeUsage(run, a.runSince, time.Now())
	}
	a.cancelSiteRequestsLocked()
	if a.failoverProbeCancel != nil {
		a.failoverProbeCancel()
	}
	a.run, a.switching = nil, true
	return run
}

func (a *app) commitRuntime(run proxyEngine, fault error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.run, a.fault, a.switching = run, fault, false
	if run != nil {
		a.runSince = time.Now()
		a.lastUsage = nil
	} else {
		a.runSince = time.Time{}
	}
	a.advanceRevisionLocked()
}

func (a *app) advanceRevisionLocked() {
	a.revision++
	if a.failoverProbeCancel != nil {
		a.failoverProbeCancel()
	}
}

func (a *app) restoreEngine(old Config, run proxyEngine) error {
	a.detachRuntime()
	if run != nil {
		run.close()
	}
	restored, err := a.startEngine(old)
	if err != nil {
		const message = "恢复原代理内核失败"
		fault := fmt.Errorf("%s: %w", message, err)
		a.logs.add("ERROR", "", message)
		err = errors.Join(err, a.platform.apply(Settings{}, ""))
		a.commitRuntime(nil, fault)
		return err
	}
	a.commitRuntime(restored, nil)
	return nil
}

func (a *app) applySettings(old Settings, next Config, running bool) error {
	if old.AutoStart != next.Settings.AutoStart {
		if err := a.platform.autoStart(next.Settings.AutoStart); err != nil {
			return fmt.Errorf("更新开机自启失败: %w", err)
		}
	}
	if running && (old.SystemProxy != next.Settings.SystemProxy || old.EnvVars != next.Settings.EnvVars ||
		next.Settings.SystemProxy && old.ProxyBypass != next.Settings.ProxyBypass) {
		return a.platform.apply(next.Settings, localAddress(next.HTTPPort))
	}
	return nil
}

func (a *app) setRunning(enabled bool) error {
	a.opMu.Lock()
	defer a.opMu.Unlock()
	return a.changeRunning(enabled)
}

func (a *app) changeRunning(enabled bool) error {
	a.mu.Lock()
	cfg, run, closing := a.cfg, a.run, a.closing
	a.mu.Unlock()
	if closing {
		return fmt.Errorf("%s 正在退出", appName)
	}
	if !enabled {
		return a.stopRuntime(nil)
	}
	if run != nil {
		return nil
	}
	a.detachRuntime()
	fail := func(err error) error {
		a.commitRuntime(nil, err)
		a.logs.add("ERROR", "", "启动本地代理失败")
		return err
	}
	if err := a.platform.apply(Settings{}, ""); err != nil {
		return fail(err)
	}
	if cfg.Settings.TUN && !processElevated() {
		a.logs.add("WARN", "", "当前未以管理员身份运行，已跳过 TUN 透明代理")
	}
	run, err := a.startEngine(cfg)
	var conflict *proxyPortConflict
	if errors.As(err, &conflict) {
		name, takeoverErr := takeOverProxyPort(conflict.port)
		if takeoverErr != nil {
			return fail(errors.Join(err, takeoverErr))
		}
		if name != "" {
			a.logs.add("INFO", "", fmt.Sprintf("已关闭 %s，正在接管本地代理端口", name))
			run, err = a.startEngine(cfg)
		}
	}
	if err != nil {
		return fail(err)
	}
	if err := a.platform.apply(cfg.Settings, localAddress(cfg.HTTPPort)); err != nil {
		run.close()
		return fail(errors.Join(err, a.platform.apply(Settings{}, "")))
	}
	a.commitRuntime(run, nil)
	a.logs.add("INFO", "", "本地代理已启动")
	return nil
}

func (a *app) startEngine(c Config) (proxyEngine, error) {
	switch c.Engine {
	case "mihomo", "singbox":
		return a.startClash(c)
	case "xray":
		return a.startXray(c)
	default:
		return a.startHTTPS(c)
	}
}

func (a *app) startHTTPS(c Config) (proxyEngine, error) {
	listeners, err := reserveProxyPorts(c.AllowLAN, 2, c.HTTPPort, c.SOCKSPort)
	if err != nil {
		return nil, err
	}
	httpListener, socksListener := listeners[0], listeners[1]
	ctx, cancel := context.WithCancel(context.Background())
	run := &proxyRuntime{cancel: cancel}
	run.httpListener = proxyListener{httpListener, run}
	run.socks = proxyListener{socksListener, run}
	ctx = context.WithValue(ctx, proxyRuntimeKey{}, run)
	run.http = &http.Server{
		Handler: a.httpProxy(ctx, &run.traffic), ReadHeaderTimeout: 10 * time.Second, IdleTimeout: 30 * time.Second,
		BaseContext: func(net.Listener) context.Context { return ctx },
	}
	go run.traffic.sample(ctx)
	go func() {
		defer httpListener.Close()
		if err := run.http.Serve(run.httpListener); !errors.Is(err, http.ErrServerClosed) {
			a.listenerFailed(run, "HTTP 监听中断")
		}
	}()
	go func() {
		for {
			conn, err := run.socks.Accept()
			if err != nil {
				if ctx.Err() == nil {
					a.listenerFailed(run, "SOCKS5 监听中断")
				}
				return
			}
			go a.socksProxy(ctx, conn, &run.traffic)
		}
	}()
	return run, nil
}

func (a *app) shutdown() error {
	a.mu.Lock()
	a.closing = true
	cancel, done := a.failoverCancel, a.failoverDone
	a.mu.Unlock()
	a.stopSelfUpdate()
	if cancel != nil {
		cancel()
		<-done
	}

	a.opMu.Lock()
	defer a.opMu.Unlock()
	return a.stopRuntime(nil)
}

func (a *app) requestAdminRestart() error {
	a.opMu.Lock()
	defer a.opMu.Unlock()
	a.mu.Lock()
	closing := a.closing
	a.mu.Unlock()
	if closing {
		return fmt.Errorf("%s 正在退出", appName)
	}
	if err := relaunchElevated(); err != nil {
		return err
	}
	a.mu.Lock()
	a.closing = true
	a.mu.Unlock()
	return nil
}

func (a *app) listenerFailed(run proxyEngine, message string) {
	// These callbacks run on separate goroutines. Engine close waits only for
	// listener/process exit, so callbacks can wait for the operation to commit.
	a.opMu.Lock()
	defer a.opMu.Unlock()
	a.mu.Lock()
	current := a.run == run && !a.closing
	a.mu.Unlock()
	if current {
		_ = a.stopRuntime(errors.New(message))
		a.logs.add("ERROR", "", message)
	}
}

func (a *app) stopRuntime(fault error) error {
	if run := a.detachRuntime(); run != nil {
		if m, ok := run.(*mihomoRuntime); ok && fault == nil && m.engine == "singbox" {
			m.finishUsage()
			a.mu.Lock()
			a.lastUsage = m.counters.usage(a.runSince)
			a.mu.Unlock()
		}
		run.close()
		a.logs.add("INFO", "", "本地代理已停止")
	}
	err := a.platform.apply(Settings{}, "")
	if err != nil {
		const restoreFault = "恢复系统代理设置失败"
		a.logs.add("ERROR", "", restoreFault)
		if fault == nil {
			fault = errors.New(restoreFault)
		}
	}
	a.commitRuntime(nil, fault)
	return err
}
