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
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sync/atomic"
	"time"
)

type mihomoRuntime struct {
	engine     string
	controller *mihomoController
	process    *mihomoProcess
	ctx        context.Context
	cancel     context.CancelFunc
	configPath string
	traffic    atomic.Pointer[mihomoTraffic]
}

type mihomoTraffic struct {
	Up   int64 `json:"up"`
	Down int64 `json:"down"`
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
	exe, err := a.coreBinary(engine)
	if err != nil {
		return nil, err
	}
	feed := c.clashFeed(engine)
	body, err := a.readClashFeed(engine, feed)
	if err != nil {
		return nil, err
	}
	listeners, err := reservePorts(c.HTTPPort, c.SOCKSPort, 0)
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
	err = awaitCore(ctx, engine, process, func(ctx context.Context) bool {
		var cfg struct {
			HTTPPort  int `json:"port"`
			SOCKSPort int `json:"socks-port"`
		}
		return m.controller.request(ctx, http.MethodGet, "/configs", nil, &cfg) == nil &&
			(engine == "singbox" || cfg.HTTPPort == c.HTTPPort && cfg.SOCKSPort == c.SOCKSPort) &&
			listenerReady(c.HTTPPort) && listenerReady(c.SOCKSPort)
	})
	if err == nil && engine == "singbox" {
		// The isolated cache can remember the previous Clash mode.
		err = m.setMode(c.Mode)
	}
	if err != nil {
		m.close()
		return nil, err
	}
	go func() {
		<-process.done
		a.listenerFailed(m, engineName(engine)+" 进程意外退出")
	}()
	go m.trackTraffic(ctx)
	go m.trackLogs(ctx, &a.logs)
	return m, nil
}

func listenerReady(port int) bool {
	conn, err := net.DialTimeout("tcp4", localAddress(port), 200*time.Millisecond)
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
				DialContext: (&net.Dialer{Timeout: time.Second}).DialContext,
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
		return nil, fmt.Errorf("%s 请求失败（HTTP %d）", m.engine, res.StatusCode)
	}
	return res, nil
}

func (m *mihomoController) request(ctx context.Context, method, path string, input, output any) error {
	ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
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

type mihomoProxy struct {
	Type string   `json:"type"`
	Now  string   `json:"now,omitempty"`
	All  []string `json:"all,omitempty"`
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

const delayURL = "https://www.gstatic.com/generate_204"

func (m *mihomoController) delay(ctx context.Context, name string, group bool) (any, error) {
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
	query := url.Values{"timeout": {"5000"}, "url": {delayURL}}
	err = m.request(ctx, http.MethodGet, path+"/delay?"+query.Encode(), nil, result)
	return result, err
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
	return result.Rules, err
}

type mihomoOverview struct {
	Connections int            `json:"connections"`
	Active      []string       `json:"active_groups"`
	Traffic     *mihomoTraffic `json:"traffic,omitempty"`
}

func (m *mihomoRuntime) overview(ctx context.Context) (mihomoOverview, error) {
	var result struct {
		Connections []struct {
			Chains []string `json:"chains"`
		} `json:"connections"`
	}
	err := m.controller.request(ctx, http.MethodGet, "/connections", nil, &result)
	view := mihomoOverview{Connections: len(result.Connections), Traffic: m.traffic.Load()}
	seen := make(map[string]bool)
	for _, connection := range result.Connections {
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
		var traffic mihomoTraffic
		if json.Unmarshal(line, &traffic) == nil {
			m.traffic.Store(&traffic)
		}
	})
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
