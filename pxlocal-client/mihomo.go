package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"time"
	"unicode"
)

type mihomoRuntime struct {
	engine     string
	tunActive  bool
	controller *mihomoController
	process    *mihomoProcess
	ctx        context.Context
	cancel     context.CancelFunc
	configPath string
	traffic    atomic.Pointer[trafficRate]
	counters   sessionCounters
}

func (m *mihomoRuntime) close() {
	m.cancel()
	m.process.stop()
	m.controller.client.CloseIdleConnections()
	_ = os.Remove(m.configPath)
}

func (m *mihomoRuntime) setMode(mode string) error {
	return m.controller.request(context.Background(), http.MethodPatch, "/configs", map[string]string{"mode": mode}, nil)
}

func (a *app) startClash(c Config) (proxyEngine, error) {
	engine := c.Engine
	tun := effectiveTUN(c)
	exe, err := a.coreBinary(engine)
	if err != nil {
		return nil, err
	}
	feed := c.clashFeed(engine)
	body, err := a.readClashFeed(engine, feed)
	if err != nil {
		return nil, err
	}
	listeners, err := reserveProxyPorts(c.AllowLAN, 2, c.HTTPPort, c.SOCKSPort, 0)
	if err != nil {
		return nil, err
	}
	defer closeListeners(listeners)
	address := listeners[2].Addr().String()
	secret := hex.EncodeToString(randBytes(32))
	home := filepath.Join(filepath.Dir(a.path), "runtime", engine, feed.ID)
	configPath := filepath.Join(home, "config.yaml")
	args := []string{"-d", home, "-f", configPath}
	var generated []byte
	if engine == "singbox" {
		configPath = filepath.Join(home, "config.json")
		args = []string{"run", "-D", home, "-c", configPath}
		generated, err = singboxRuntimeJSON(body, c, address, secret)
	} else {
		generated, err = mihomoRuntimeYAML(body, c, address, secret)
	}
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(home, 0700); err != nil || writeFile(configPath, generated) != nil {
		return nil, fmt.Errorf("无法写入 %s 运行配置", engineName(engine))
	}
	closeListeners(listeners)
	process, err := startCoreProcess(exe, home, args...)
	if err != nil {
		_ = os.Remove(configPath)
		return nil, fmt.Errorf("无法启动 %s，请检查内核文件与 Windows 权限", engineName(engine))
	}
	ctx, cancel := context.WithCancel(context.Background())
	m := &mihomoRuntime{
		engine: engine, controller: newMihomoController(address, secret), process: process, ctx: ctx, cancel: cancel, configPath: configPath,
	}
	m.controller.engine = engineName(engine)
	var tunNotReady bool
	err = awaitCore(ctx, engine, process, func(ctx context.Context) bool {
		var cfg struct {
			HTTPPort  int `json:"port"`
			SOCKSPort int `json:"socks-port"`
			TUN       struct {
				Enable bool `json:"enable"`
			} `json:"tun"`
		}
		probeCtx, cancel := context.WithTimeout(ctx, 500*time.Millisecond)
		defer cancel()
		if m.controller.request(probeCtx, http.MethodGet, "/configs", nil, &cfg) != nil ||
			engine == "mihomo" && (cfg.HTTPPort != c.HTTPPort || cfg.SOCKSPort != c.SOCKSPort) ||
			!listenerReady(ctx, c.HTTPPort) || !listenerReady(ctx, c.SOCKSPort) {
			return false
		}
		// Mihomo can serve HTTP and SOCKS5 even after failing to open its TUN device.
		tunNotReady = tun && engine == "mihomo" && !cfg.TUN.Enable
		return !tunNotReady
	})
	if err != nil && tunNotReady {
		err = errors.New("Mihomo TUN 虚拟网卡启动失败，请检查管理员权限与虚拟网卡状态")
	}
	if err == nil && engine == "singbox" {
		// The isolated cache can remember the previous Clash mode.
		err = m.setMode(c.Mode)
	}
	if err != nil {
		m.close()
		return nil, err
	}
	if err := m.controller.restoreSelections(ctx, c.XrayGroups); err != nil {
		a.logs.add("WARN", "", "未能恢复全部策略组选择："+err.Error())
	}
	m.tunActive = tun
	go func() {
		<-process.done
		a.listenerFailed(m, engineName(engine)+" 进程意外退出")
	}()
	go m.trackTraffic(ctx)
	go m.trackLogs(ctx, &a.logs)
	return m, nil
}

func listenerReady(ctx context.Context, port int) bool {
	dialer := net.Dialer{Timeout: 150 * time.Millisecond}
	conn, err := dialer.DialContext(ctx, "tcp4", localAddress(port))
	if err != nil {
		return false
	}
	_ = conn.Close()
	return true
}

type mihomoController struct {
	engine string
	base   string
	secret string
	client *http.Client
}

func newMihomoController(address, secret string) *mihomoController {
	return &mihomoController{
		base: "http://" + address, secret: secret, engine: "Mihomo",
		client: &http.Client{
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
			Transport: &http.Transport{
				DialContext: (&net.Dialer{Timeout: 200 * time.Millisecond}).DialContext,
			},
		},
	}
}

func (m *mihomoController) open(ctx context.Context, method, path string, input any) (*http.Response, error) {
	var body io.Reader
	if input != nil {
		b, err := json.Marshal(input)
		if err != nil {
			return nil, fmt.Errorf("%s 请求格式无效", m.engine)
		}
		body = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, m.base+path, body)
	if err != nil {
		return nil, fmt.Errorf("%s 请求格式无效", m.engine)
	}
	req.Header.Set("Authorization", "Bearer "+m.secret)
	if input != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	res, err := m.client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("无法访问 %s 控制接口", m.engine)
	}
	if res.StatusCode < 200 || res.StatusCode >= 300 {
		res.Body.Close()
		return nil, &controllerStatusError{m.engine, res.StatusCode}
	}
	return res, nil
}

type controllerStatusError struct {
	engine string
	status int
}

func (e *controllerStatusError) Error() string {
	return fmt.Sprintf("%s 请求失败（HTTP %d）", e.engine, e.status)
}

func (m *mihomoController) flushDNS(ctx context.Context) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	paths := []string{"/cache/fakeip/flush"}
	if m.engine == "Mihomo" {
		paths = []string{"/cache/dns/flush", "/cache/fakeip/flush"}
	}
	var failures error
	flushed := make([]string, 0, len(paths))
	for _, path := range paths {
		if err := m.request(ctx, http.MethodPost, path, nil, nil); err != nil {
			var status *controllerStatusError
			if errors.As(err, &status) && (status.status == http.StatusNotFound ||
				m.engine == "sing-box" && (status.status == http.StatusMethodNotAllowed || status.status == http.StatusNotImplemented)) {
				continue
			}
			failures = errors.Join(failures, err)
			continue
		}
		label := "Fake-IP"
		if path == "/cache/dns/flush" {
			label = "DNS"
		}
		flushed = append(flushed, label)
	}
	if failures != nil {
		return "", failures
	}
	if len(flushed) == 0 {
		return "当前 " + m.engine + " 版本暂不支持清理 DNS 缓存", nil
	}
	return "已清理 " + strings.Join(flushed, " 和 ") + " 缓存", nil
}

func (m *mihomoController) request(ctx context.Context, method, path string, input, output any) error {
	ctx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	res, err := m.open(ctx, method, path, input)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if output != nil && readJSONLimit(res.Body, output, maxYAML) != nil {
		return fmt.Errorf("无法解析 %s 响应", m.engine)
	}
	return nil
}

func (m *mihomoController) closeConnection(ctx context.Context, id string) error {
	if strings.TrimSpace(id) == "" || id == "." || strings.Contains(id, "..") ||
		strings.ContainsAny(id, "/\\") || strings.ContainsFunc(id, unicode.IsControl) {
		return errors.New("连接 ID 无效")
	}
	return m.deleteConnections(ctx, "/connections/"+url.PathEscape(id))
}

func (m *mihomoController) closeAllConnections(ctx context.Context) error {
	return m.deleteConnections(ctx, "/connections")
}

func (m *mihomoController) deleteConnections(ctx context.Context, path string) error {
	ctx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	res, err := m.open(ctx, http.MethodDelete, path, nil)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusNoContent && res.StatusCode != http.StatusOK {
		return fmt.Errorf("%s 请求失败（HTTP %d）", m.engine, res.StatusCode)
	}
	return nil
}

type mihomoProxy struct {
	Type    string               `json:"type"`
	Now     string               `json:"now,omitempty"`
	All     []string             `json:"all,omitempty"`
	History []mihomoDelayHistory `json:"history,omitempty"`
}

type mihomoDelayHistory struct {
	Time  string `json:"time,omitempty"`
	Delay int    `json:"delay"`
}

type targetDelay struct {
	Alive   bool                 `json:"alive"`
	History []mihomoDelayHistory `json:"history"`
}

// Mihomo's global history also includes unrelated targets and HTTP failures.
// Read the per-URL result locally. The URLs may contain signed parameters.
func (m *mihomoController) displayProxies(ctx context.Context, rawURL string) (map[string]mihomoProxy, error) {
	if m.engine != "Mihomo" {
		return m.proxies(ctx)
	}
	var result struct {
		Proxies map[string]struct {
			mihomoProxy
			Extra json.RawMessage `json:"extra"`
		} `json:"proxies"`
	}
	if err := m.request(ctx, http.MethodGet, "/proxies", nil, &result); err != nil {
		return nil, err
	}
	target := effectiveDelayURL(rawURL)
	nodes := make(map[string]mihomoProxy, len(result.Proxies))
	for id, entry := range result.Proxies {
		proxy := entry.mihomoProxy
		proxy.History = nil
		var byURL map[string]targetDelay
		if len(entry.Extra) > 0 && json.Unmarshal(entry.Extra, &byURL) == nil {
			if check, ok := byURL[target]; ok && check.Alive {
				proxy.History = check.History
			}
		}
		nodes[id] = proxy
	}
	return nodes, nil
}

func (m *mihomoController) proxies(ctx context.Context) (map[string]mihomoProxy, error) {
	var result struct {
		Proxies map[string]mihomoProxy `json:"proxies"`
	}
	err := m.request(ctx, http.MethodGet, "/proxies", nil, &result)
	return result.Proxies, err
}

func proxyPath(root, name string) (string, error) {
	if name == "" || name == "." || name == ".." {
		return "", errors.New("节点或策略组名称无效")
	}
	return root + url.PathEscape(name), nil
}

func (m *mihomoController) selectProxy(ctx context.Context, group, name string) error {
	path, err := proxyPath("/proxies/", group)
	if err != nil {
		return err
	}
	return m.request(ctx, http.MethodPut, path, map[string]string{"name": name}, nil)
}

func (m *mihomoController) restoreSelections(ctx context.Context, selections map[string]string) error {
	if len(selections) == 0 {
		return nil
	}
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	proxies, err := m.proxies(ctx)
	if err != nil {
		return err
	}
	var restoreErr error
	for _, group := range slices.Sorted(maps.Keys(selections)) {
		name, proxy := selections[group], proxies[group]
		if policySelector(proxy.Type) && proxy.Now != name && slices.Contains(proxy.All, name) {
			restoreErr = errors.Join(restoreErr, m.selectProxy(ctx, group, name))
		}
		if ctx.Err() != nil {
			break
		}
	}
	return restoreErr
}

func (m *mihomoController) delay(ctx context.Context, name string, group bool, rawURL string) (any, error) {
	root := "/proxies/"
	var single struct {
		Delay int `json:"delay"`
	}
	var members map[string]int
	var result any = &single
	if group {
		root, result = "/group/", &members
	}
	path, err := proxyPath(root, name)
	if err != nil {
		return nil, err
	}
	if _, err := resolveDelayHost(ctx, rawURL); err != nil {
		return nil, err
	}
	query := url.Values{"timeout": {"5000"}, "url": {effectiveDelayURL(rawURL)}}
	if m.engine == "Mihomo" {
		query.Set("expected", "204")
	}
	if err := m.request(ctx, http.MethodGet, path+"/delay?"+query.Encode(), nil, result); err != nil {
		return nil, err
	}
	if !group && single.Delay <= 0 {
		return nil, errors.New("测速未返回有效延迟")
	}
	if !group && m.engine == "Mihomo" {
		var proxy struct {
			Extra map[string]targetDelay `json:"extra"`
		}
		if err := m.request(ctx, http.MethodGet, path, nil, &proxy); err != nil {
			return nil, err
		}
		check, ok := proxy.Extra[effectiveDelayURL(rawURL)]
		if !ok {
			return nil, errors.New("内核未返回此测速地址的检测结果")
		}
		if !check.Alive {
			return nil, errors.New("测速地址未返回 HTTP 204")
		}
	}
	return result, nil
}

type mihomoRule struct {
	Type    string `json:"type"`
	Payload string `json:"payload"`
	Proxy   string `json:"proxy"`
}

func (m *mihomoController) rules(ctx context.Context) ([]mihomoRule, error) {
	var result struct {
		Rules []mihomoRule `json:"rules"`
	}
	err := m.request(ctx, http.MethodGet, "/rules", nil, &result)
	for i := range result.Rules {
		rule := &result.Rules[i]
		rule.Payload = publicRulePayload(rule.Type, rule.Payload)
	}
	return result.Rules, err
}

type mihomoOverview struct {
	Connections int          `json:"connections"`
	Active      []string     `json:"active_groups"`
	Traffic     *trafficRate `json:"traffic,omitempty"`
}

type mihomoConnection struct {
	ID       string `json:"id"`
	Metadata struct {
		Host            string          `json:"host"`
		DestinationIP   string          `json:"destinationIP"`
		DestinationPort json.RawMessage `json:"destinationPort"`
		SourcePort      json.RawMessage `json:"sourcePort"`
		Network         string          `json:"network"`
		Process         string          `json:"process"`
		ProcessPath     string          `json:"processPath"`
	} `json:"metadata"`
	Chains      []string  `json:"chains"`
	Rule        string    `json:"rule"`
	RulePayload string    `json:"rulePayload"`
	Upload      int64     `json:"upload"`
	Download    int64     `json:"download"`
	Start       time.Time `json:"start"`
}

func processBasename(value string) string {
	if i := strings.LastIndexAny(value, "/\\"); i >= 0 {
		value = value[i+1:]
	}
	value = strings.TrimSpace(value)
	if !validProcessName(value) {
		return ""
	}
	return value
}

func (c mihomoConnection) processName() string {
	return firstName(processBasename(c.Metadata.Process), processBasename(c.Metadata.ProcessPath))
}

func publicRulePayload(kind, payload string) string {
	switch strings.NewReplacer("-", "", "_", "").Replace(strings.ToLower(kind)) {
	case "processpath", "processpathregex":
		return ""
	case "processname":
		return processBasename(payload)
	}
	return payload
}

func (m *mihomoController) connections(ctx context.Context) ([]mihomoConnection, error) {
	var result struct {
		Connections []mihomoConnection `json:"connections"`
	}
	err := m.request(ctx, http.MethodGet, "/connections", nil, &result)
	return result.Connections, err
}

func (m *mihomoRuntime) overview(ctx context.Context) (mihomoOverview, error) {
	var result struct {
		connectionTotals
		Connections []mihomoConnection `json:"connections"`
	}
	started := time.Now()
	err := m.controller.request(ctx, http.MethodGet, "/connections", nil, &result)
	if err == nil && m.engine == "singbox" {
		m.recordTotals(result.connectionTotals, started)
	}
	connections := result.Connections
	view := mihomoOverview{Connections: len(connections), Traffic: m.traffic.Load().live(time.Now())}
	seen := make(map[string]bool)
	for _, connection := range connections {
		for _, name := range connection.Chains {
			if !seen[name] {
				seen[name] = true
				view.Active = append(view.Active, name)
			}
		}
	}
	return view, err
}

func (m *mihomoRuntime) stream(ctx context.Context, path string, consume func([]byte)) {
	for ctx.Err() == nil {
		res, err := m.controller.open(ctx, http.MethodGet, path, nil)
		if err == nil {
			scanner := bufio.NewScanner(res.Body)
			for scanner.Scan() {
				consume(scanner.Bytes())
			}
			res.Body.Close()
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(time.Second):
		}
	}
}

func (m *mihomoRuntime) trackTraffic(ctx context.Context) {
	m.stream(ctx, "/traffic", func(line []byte) {
		m.acceptTraffic(line, time.Now())
	})
}

func (m *mihomoRuntime) acceptTraffic(line []byte, now time.Time) {
	var current struct {
		Up        *int64 `json:"up"`
		Down      *int64 `json:"down"`
		UpTotal   *int64 `json:"upTotal"`
		DownTotal *int64 `json:"downTotal"`
	}
	if json.Unmarshal(line, &current) != nil || current.Up == nil || current.Down == nil || *current.Up < 0 || *current.Down < 0 {
		m.traffic.Store(nil)
		return
	}
	m.traffic.Store(&trafficRate{Up: *current.Up, Down: *current.Down, measured: now})
	if m.engine != "singbox" && current.UpTotal != nil && current.DownTotal != nil {
		m.counters.record(*current.UpTotal, *current.DownTotal, now)
	}
}

func (m *mihomoRuntime) trackLogs(ctx context.Context, logs *logBuffer) {
	var proxies map[string]mihomoProxy
	var lastRefresh time.Time
	levelParam := "warning"
	if m.engine == "singbox" {
		levelParam = "warn"
	}
	m.stream(ctx, "/logs?level="+levelParam, func(line []byte) {
		var event struct {
			Type    string `json:"type"`
			Payload string `json:"payload"`
		}
		if json.Unmarshal(line, &event) != nil {
			return
		}
		level := "WARN"
		if event.Type == "error" {
			level = "ERROR"
		}
		if time.Since(lastRefresh) > 15*time.Second {
			lastRefresh = time.Now()
			lookup, cancel := context.WithTimeout(ctx, time.Second)
			if updated, err := m.controller.proxies(lookup); err == nil {
				proxies = updated
			}
			cancel()
		}
		logs.add(level, "", coreLogSummary(m.engine, event.Payload, proxies))
	})
}
