package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"slices"
	"sync"
	"time"
)

type probeResult struct {
	At        time.Time `json:"at"`
	LatencyMS int64     `json:"latency_ms"`
	Error     string    `json:"error,omitempty"`
}

type app struct {
	mu       sync.Mutex
	cfg      Config
	rules    rules
	revision uint64
	probes   map[string]probeResult
	run      proxyEngine
	closing  bool
	fault    string
	logs     logBuffer

	syncMu  sync.Mutex
	syncing map[string]bool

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
}

func (run *proxyRuntime) close() {
	run.cancel()
	_ = run.http.Close()
	_ = run.httpListener.Close()
	_ = run.socks.Close()
}

func (*proxyRuntime) setMode(string) error { return nil }

func (a *app) routing() (Config, rules) {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.cfg, a.rules
}

func (a *app) statusLocked() string {
	if a.fault != "" || a.run != nil && a.cfg.Engine == "https" && a.cfg.Mode != "direct" && a.probes[a.cfg.Active].Error != "" {
		return "error"
	}
	if a.run != nil {
		return "running"
	}
	return "stopped"
}

func (a *app) recordProbe(p Profile, elapsed time.Duration, err error) probeResult {
	result := probeResult{At: time.Now(), LatencyMS: elapsed.Milliseconds()}
	if err != nil {
		result.Error = err.Error()
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if current, exists := a.cfg.profile(p.ID); exists && current == p {
		a.probes[p.ID] = result
	}
	return result
}

func (a *app) testNode(ctx context.Context, id string) (probeResult, error) {
	cfg, _ := a.routing()
	p, ok := cfg.profile(id)
	if !ok {
		return probeResult{}, errors.New("未找到节点")
	}
	ctx, cancel := context.WithTimeout(ctx, connectTimeout)
	defer cancel()
	conn, elapsed, err := upstreamConnect(ctx, p, "example.com:443")
	if conn != nil {
		conn.Close()
	}
	result := a.recordProbe(p, elapsed, err)
	if err != nil {
		a.logs.add("ERROR", "", result.Error)
	} else {
		a.logs.add("PROXY", "", "节点 TLS 与 CONNECT 测试成功")
	}
	return result, nil
}

func (a *app) update(edit func(*Config) error) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.updateLocked(edit)
}

func (a *app) updateLocked(edit func(*Config) error) error {
	if a.closing {
		return fmt.Errorf("%s 正在退出", appName)
	}
	next := a.cfg
	next.Profiles = slices.Clone(next.Profiles)
	next.Feeds = slices.Clone(next.Feeds)
	if err := edit(&next); err != nil {
		return err
	}
	compiled, err := next.validate()
	if err != nil {
		return err
	}
	if next.HTTPPort == a.controlPort || next.SOCKSPort == a.controlPort {
		return errors.New("该端口已用于当前本地控制页")
	}
	if a.run != nil && (next.HTTPPort != a.cfg.HTTPPort || next.SOCKSPort != a.cfg.SOCKSPort) {
		return errors.New("请先停止代理再修改监听端口")
	}
	old := a.cfg
	restart := a.run != nil && (next.Engine != old.Engine || next.Engine == "mihomo" &&
		(next.MihomoFeed != old.MihomoFeed || next.mihomoProfile().YAML != old.mihomoProfile().YAML))
	if next.Engine == "mihomo" && (next.Engine != old.Engine || restart) {
		if _, err := a.mihomoBinary(); err != nil {
			return err
		}
		if next.mihomoProfile().YAML == "" && a.run != nil {
			return errors.New("请先导入并选择 Mihomo 订阅")
		}
	}
	modeChanged := a.run != nil && !restart && next.Mode != old.Mode
	if restart {
		a.run.close()
		a.run, err = a.startEngine(next)
		if err != nil {
			return errors.Join(err, a.restoreEngineLocked(old))
		}
	} else if modeChanged {
		if err := a.run.setMode(next.Mode); err != nil {
			// A timed-out PATCH may already have taken effect.
			return errors.Join(err, a.restoreModeLocked(old))
		}
	}
	if err := writeJSON(a.path, next); err != nil {
		return errors.Join(errors.New("保存配置失败"), a.restoreRuntimeLocked(old, restart, modeChanged))
	}
	if err := a.applySettings(old.Settings, next.Settings); err != nil {
		restoreErr := errors.Join(a.applySettings(next.Settings, old.Settings), writeJSON(a.path, old),
			a.restoreRuntimeLocked(old, restart, modeChanged))
		if restoreErr != nil {
			a.fault = "Windows 代理设置恢复失败，请查看 proxy-backup.json"
		}
		return errors.Join(err, restoreErr)
	}
	for id := range a.probes {
		prev, _ := a.cfg.profile(id)
		if updated, ok := next.profile(id); !ok || updated != prev {
			delete(a.probes, id)
		}
	}
	a.cfg, a.rules = next, compiled
	if restart || next.Engine != old.Engine {
		a.fault = ""
		switch {
		case next.Engine == old.Engine:
			a.logs.add("INFO", "", "已重新加载 Mihomo 订阅")
		case next.Engine == "mihomo":
			a.logs.add("INFO", "", "已切换到 Mihomo 内核")
		default:
			a.logs.add("INFO", "", "已切换到内置 HTTPS 内核")
		}
	}
	a.revision++
	return nil
}

func (a *app) restoreRuntimeLocked(old Config, restart, modeChanged bool) error {
	if restart {
		return a.restoreEngineLocked(old)
	}
	if modeChanged {
		return a.restoreModeLocked(old)
	}
	return nil
}

func (a *app) restoreModeLocked(old Config) error {
	if err := a.run.setMode(old.Mode); err != nil {
		return a.restoreEngineLocked(old)
	}
	return nil
}

func (a *app) restoreEngineLocked(old Config) error {
	if a.run != nil {
		a.run.close()
	}
	var err error
	a.run, err = a.startEngine(old)
	if err != nil {
		a.fault = "恢复原代理内核失败"
		a.logs.add("ERROR", "", a.fault)
		return errors.Join(err, a.platform.apply(Settings{}, ""))
	}
	return nil
}

func (a *app) applySettings(old, next Settings) error {
	if old.AutoStart != next.AutoStart {
		if err := a.platform.autoStart(next.AutoStart); err != nil {
			return fmt.Errorf("更新开机自启失败: %w", err)
		}
	}
	if a.run != nil && (old.SystemProxy != next.SystemProxy || old.EnvVars != next.EnvVars) {
		return a.platform.apply(next, localAddress(a.cfg.HTTPPort))
	}
	return nil
}

func (a *app) setRunning(enabled bool) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.closing {
		return fmt.Errorf("%s 正在退出", appName)
	}
	if !enabled {
		return a.stopLocked()
	}
	if a.run != nil {
		return nil
	}
	fail := func(err error) error {
		a.fault = err.Error()
		a.logs.add("ERROR", "", "启动本地代理失败")
		return err
	}
	if err := a.platform.apply(Settings{}, ""); err != nil {
		return fail(err)
	}
	run, err := a.startEngine(a.cfg)
	if err != nil {
		return fail(err)
	}
	if err := a.platform.apply(a.cfg.Settings, localAddress(a.cfg.HTTPPort)); err != nil {
		run.close()
		return fail(errors.Join(err, a.platform.apply(Settings{}, "")))
	}
	a.run, a.fault = run, ""
	a.logs.add("INFO", "", "本地代理已启动")
	return nil
}

func (a *app) startEngine(c Config) (proxyEngine, error) {
	if c.Engine == "mihomo" {
		return a.startMihomo(c)
	}
	return a.startHTTPS(c)
}

func (a *app) startHTTPS(c Config) (proxyEngine, error) {
	httpListener, err := net.Listen("tcp4", localAddress(c.HTTPPort))
	if err != nil {
		return nil, fmt.Errorf("无法监听 HTTP 端口 %d", c.HTTPPort)
	}
	socksListener, err := net.Listen("tcp4", localAddress(c.SOCKSPort))
	if err != nil {
		httpListener.Close()
		return nil, fmt.Errorf("无法监听 SOCKS5 端口 %d", c.SOCKSPort)
	}
	ctx, cancel := context.WithCancel(context.Background())
	server := &http.Server{
		Handler: a.httpProxy(ctx), ReadHeaderTimeout: 10 * time.Second, IdleTimeout: 30 * time.Second,
		BaseContext: func(net.Listener) context.Context { return ctx },
	}
	run := &proxyRuntime{cancel: cancel, http: server, httpListener: httpListener, socks: socksListener}
	go func() {
		defer httpListener.Close()
		if err := server.Serve(httpListener); !errors.Is(err, http.ErrServerClosed) {
			a.listenerFailed(run, "HTTP 监听中断")
		}
	}()
	go func() {
		for {
			conn, err := socksListener.Accept()
			if err != nil {
				if ctx.Err() == nil {
					a.listenerFailed(run, "SOCKS5 监听中断")
				}
				return
			}
			go a.socksProxy(ctx, conn)
		}
	}()
	return run, nil
}

func (a *app) shutdown() error {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.closing = true
	return a.stopLocked()
}

func (a *app) listenerFailed(run proxyEngine, message string) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.run != run {
		return
	}
	_ = a.stopLocked()
	a.fault = message
	a.logs.add("ERROR", "", message)
}

func (a *app) stopLocked() error {
	if a.run != nil {
		a.run.close()
		a.run = nil
		a.logs.add("INFO", "", "本地代理已停止")
	}
	err := a.platform.apply(Settings{}, "")
	a.fault = ""
	if err != nil {
		a.fault = "恢复 Windows 代理设置失败"
		a.logs.add("ERROR", "", a.fault)
	}
	return err
}
