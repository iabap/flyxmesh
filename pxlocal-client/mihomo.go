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
	"strings"
	"sync/atomic"
	"time"
)

type mihomoRuntime struct {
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

func (a *app) startMihomo(c Config) (proxyEngine, error) {
	exe, err := a.mihomoBinary()
	if err != nil {
		return nil, err
	}
	feed := c.mihomoProfile()
	if !safeProfileID(feed.ID) || !safeProfileID(feed.YAML) {
		return nil, errors.New("请先导入并选择 Mihomo 订阅")
	}
	f, err := os.Open(a.profilePath(feed))
	if err != nil {
		return nil, errors.New("Mihomo 订阅文件缺失，请重新同步或导入")
	}
	body, err := io.ReadAll(io.LimitReader(f, maxYAML+1))
	_ = f.Close()
	if err != nil {
		return nil, errors.New("无法读取 Mihomo 订阅文件")
	}

	proxyPorts := make([]net.Listener, 0, 2)
	for _, port := range []int{c.HTTPPort, c.SOCKSPort} {
		listener, err := net.Listen("tcp4", localAddress(port))
		if err != nil {
			for _, l := range proxyPorts {
				_ = l.Close()
			}
			return nil, fmt.Errorf("无法监听本地代理端口 %d", port)
		}
		proxyPorts = append(proxyPorts, listener)
	}
	for _, l := range proxyPorts {
		defer l.Close()
	}
	controllerListener, err := net.Listen("tcp4", localAddress(0))
	if err != nil {
		return nil, errors.New("无法分配 Mihomo 控制端口")
	}
	defer controllerListener.Close()

	address := controllerListener.Addr().String()
	secret := hex.EncodeToString(randBytes(32))
	generated, err := mihomoRuntimeYAML(body, c, address, secret)
	if err != nil {
		return nil, err
	}
	home := filepath.Join(filepath.Dir(a.path), "runtime", "mihomo", feed.ID)
	configPath := filepath.Join(home, "config.yaml")
	if err := os.MkdirAll(home, 0700); err != nil || writeFile(configPath, generated) != nil {
		return nil, errors.New("无法写入 Mihomo 运行配置")
	}

	for _, l := range proxyPorts {
		_ = l.Close()
	}
	_ = controllerListener.Close()
	process, err := startMihomoProcess(exe, home, configPath)
	if err != nil {
		_ = os.Remove(configPath)
		return nil, errors.New("无法启动 Mihomo，请检查内核文件与 Windows 权限")
	}
	ctx, cancel := context.WithCancel(context.Background())
	m := &mihomoRuntime{
		controller: newMihomoController(address, secret), process: process, ctx: ctx, cancel: cancel, configPath: configPath,
	}
	if err := m.awaitReady(c); err != nil {
		m.close()
		return nil, err
	}
	go func() {
		<-process.done
		a.listenerFailed(m, "Mihomo 进程意外退出")
	}()
	go m.trackTraffic(ctx)
	go m.trackLogs(ctx, &a.logs)
	return m, nil
}

func (m *mihomoRuntime) awaitReady(c Config) error {
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-m.process.done:
			return errors.New("Mihomo 启动失败，请检查订阅配置和内核文件")
		case <-ctx.Done():
			return errors.New("Mihomo 启动超时或代理端口未就绪")
		case <-ticker.C:
			var cfg struct {
				HTTPPort  int `json:"port"`
				SOCKSPort int `json:"socks-port"`
			}
			if m.controller.request(ctx, http.MethodGet, "/configs", nil, &cfg) == nil &&
				cfg.HTTPPort == c.HTTPPort && cfg.SOCKSPort == c.SOCKSPort &&
				listenerReady(c.HTTPPort) && listenerReady(c.SOCKSPort) {
				return nil
			}
		}
	}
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
	base   string
	secret string
	client *http.Client
}

func newMihomoController(address, secret string) *mihomoController {
	return &mihomoController{
		base: "http://" + address, secret: secret,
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
			return nil, errors.New("Mihomo 请求格式无效")
		}
		body = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, m.base+path, body)
	if err != nil {
		return nil, errors.New("Mihomo 请求格式无效")
	}
	req.Header.Set("Authorization", "Bearer "+m.secret)
	if input != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	res, err := m.client.Do(req)
	if err != nil {
		return nil, errors.New("无法访问 Mihomo 控制接口")
	}
	if res.StatusCode < 200 || res.StatusCode >= 300 {
		res.Body.Close()
		return nil, fmt.Errorf("Mihomo 请求失败（HTTP %d）", res.StatusCode)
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
		return errors.New("无法解析 Mihomo 响应")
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
	query := url.Values{"timeout": {"5000"}, "url": {"https://www.gstatic.com/generate_204"}}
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
	m.stream(ctx, "/logs?level=warning", func(line []byte) {
		var event struct {
			Type    string `json:"type"`
			Payload string `json:"payload"`
		}
		if json.Unmarshal(line, &event) != nil {
			return
		}
		level, message := "WARN", "Mihomo 运行警告"
		if event.Type == "error" {
			level, message = "ERROR", "Mihomo 运行错误"
		}
		payload := strings.ToLower(event.Payload)
		switch {
		case strings.Contains(payload, "provider"):
			message = "Mihomo 规则或节点提供者更新异常"
		case strings.Contains(payload, "dns"):
			message = "Mihomo DNS 请求异常"
		case strings.Contains(payload, "dial"):
			message = "Mihomo 上游连接异常"
		}
		logs.add(level, "", message)
	})
}
