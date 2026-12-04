package main

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"time"
)

type xrayRuntime struct {
	process    *mihomoProcess
	configPath string
}

func (r *xrayRuntime) close() {
	r.process.stop()
	_ = os.Remove(r.configPath)
}

// Xray mode changes are handled as transactional restarts by updateLocked.
func (*xrayRuntime) setMode(string) error {
	return errors.New("Xray 切换模式需重新加载配置")
}

func (a *app) xrayNodes(c Config) []xrayNode {
	nodes := []xrayNode{}
	for _, feed := range c.Feeds {
		if !safeProfileID(feed.ID) || !safeProfileID(feed.Base64) {
			continue
		}
		if body, err := readProfileFile(a.cachePath(feed.ID, feed.Base64, ".txt")); err == nil {
			list, _ := parseXraySubscription(body, feed.ID)
			nodes = append(nodes, list...)
		}
	}
	return nodes
}

func selectedXrayNode(id string, nodes []xrayNode) xrayNode {
	for _, node := range nodes {
		if node.ID == id {
			return node
		}
	}
	if len(nodes) != 0 {
		return nodes[0]
	}
	return xrayNode{}
}

func (a *app) engineNeedsRestart(old, next Config) bool {
	if next.Engine != old.Engine {
		return true
	}
	switch next.Engine {
	case "mihomo", "singbox":
		prev, current := old.clashFeed(old.Engine), next.clashFeed(next.Engine)
		return prev.ID != current.ID || prev.clashVersion(old.Engine) != current.clashVersion(next.Engine)
	case "xray":
		if next.Mode != old.Mode || next.Rules != old.Rules || next.XrayActive != old.XrayActive {
			return true
		}
		return !slices.EqualFunc(old.Feeds, next.Feeds, func(a, b Feed) bool { return a.ID == b.ID && a.Base64 == b.Base64 }) &&
			selectedXrayNode(old.XrayActive, a.xrayNodes(old)).ID != selectedXrayNode(next.XrayActive, a.xrayNodes(next)).ID
	}
	return false
}

func (a *app) startXray(c Config) (proxyEngine, error) {
	exe, err := a.coreBinary("xray")
	if err != nil {
		return nil, err
	}
	body, err := xrayRuntimeJSON(c, selectedXrayNode(c.XrayActive, a.xrayNodes(c)))
	if err != nil {
		return nil, err
	}
	listeners, err := reservePorts(c.HTTPPort, c.SOCKSPort)
	if err != nil {
		return nil, err
	}
	defer closeListeners(listeners)
	home := filepath.Join(filepath.Dir(a.path), "runtime", "xray")
	if err := os.MkdirAll(home, 0700); err != nil {
		return nil, errors.New("无法创建 Xray 运行目录")
	}
	path := filepath.Join(home, "config.json")
	if err := writeFile(path, body); err != nil {
		return nil, errors.New("无法写入 Xray 运行配置")
	}
	closeListeners(listeners)
	process, err := startCoreProcess(exe, home, "run", "-config", path)
	if err != nil {
		_ = os.Remove(path)
		return nil, errors.New("无法启动 Xray，请检查内核文件与 Windows 权限")
	}
	run := &xrayRuntime{process, path}
	if err := awaitCore(context.Background(), "xray", process, func(context.Context) bool {
		return listenerReady(c.HTTPPort) && listenerReady(c.SOCKSPort)
	}); err != nil {
		run.close()
		return nil, err
	}
	go func() {
		<-process.done
		a.listenerFailed(run, "Xray 进程意外退出")
	}()
	return run, nil
}

var xrayProbeSlots = make(chan struct{}, 4)

func (a *app) testXray(ctx context.Context, id string) (probeResult, error) {
	a.mu.Lock()
	node := selectedXrayNode(id, a.xrayNodes(a.cfg))
	a.mu.Unlock()
	if id == "" || node.ID != id {
		return probeResult{}, errors.New("未找到 Xray 节点")
	}
	select {
	case xrayProbeSlots <- struct{}{}:
		defer func() { <-xrayProbeSlots }()
	case <-ctx.Done():
		return probeResult{}, ctx.Err()
	}
	elapsed, err := a.measureXray(ctx, node)
	result := probeResult{At: time.Now(), LatencyMS: elapsed.Milliseconds()}
	if err != nil {
		result.Error = err.Error()
	}
	return result, nil
}

func (a *app) measureXray(ctx context.Context, node xrayNode) (time.Duration, error) {
	exe, err := a.coreBinary("xray")
	if err != nil {
		return 0, err
	}
	home, err := os.MkdirTemp(filepath.Dir(a.path), ".xray-test-")
	if err != nil {
		return 0, errors.New("无法创建 Xray 测速目录")
	}
	defer os.RemoveAll(home)
	listeners, err := reservePorts(0, 0)
	if err != nil {
		return 0, err
	}
	defer closeListeners(listeners)
	c := defaults()
	c.Mode, c.Rules = "global", RuleText{}
	c.HTTPPort, c.SOCKSPort = listenerPort(listeners[0]), listenerPort(listeners[1])
	body, err := xrayRuntimeJSON(c, node)
	if err != nil {
		return 0, err
	}
	path := filepath.Join(home, "config.json")
	if err := writeFile(path, body); err != nil {
		return 0, errors.New("无法写入 Xray 测速配置")
	}
	closeListeners(listeners)
	process, err := startCoreProcess(exe, home, "run", "-config", path)
	if err != nil {
		return 0, errors.New("无法启动 Xray 测速实例")
	}
	defer process.stop()
	if err := awaitCore(ctx, "xray", process, func(context.Context) bool { return listenerReady(c.HTTPPort) }); err != nil {
		return 0, err
	}
	transport := &http.Transport{Proxy: http.ProxyURL(testProxyURL(c.HTTPPort))}
	defer transport.CloseIdleConnections()
	client := &http.Client{
		Transport: transport, Timeout: 5 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, delayURL, nil)
	if err != nil {
		return 0, errors.New("无法生成测速请求")
	}
	start := time.Now()
	response, err := client.Do(req)
	if err != nil {
		return 0, coreProbeError("Xray", err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusNoContent {
		return 0, fmt.Errorf("测速请求失败（HTTP %d）", response.StatusCode)
	}
	return time.Since(start), nil
}
