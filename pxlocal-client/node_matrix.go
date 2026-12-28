package main

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"go.yaml.in/yaml/v3"
)

const matrixNodeLimit = 8

var (
	matrixNodeSlots  = make(chan struct{}, 2)
	matrixClashSlots = make(chan struct{}, 1)
	matrixSiteIDs    = []string{"google", "chatgpt", "gemini", "claude", "netflix"}
)

type nodeMatrixResponse struct {
	Engine  string          `json:"engine"`
	Group   string          `json:"group,omitempty"`
	Sites   []string        `json:"sites"`
	Results []nodeMatrixRow `json:"results"`
}

type nodeMatrixRow struct {
	ID       string                    `json:"id"`
	Name     string                    `json:"name"`
	Protocol string                    `json:"protocol,omitempty"`
	DelayMS  int64                     `json:"delay_ms,omitempty"`
	Error    string                    `json:"error,omitempty"`
	Region   string                    `json:"region,omitempty"`
	Sites    map[string]nodeMatrixSite `json:"sites"`
}

type nodeMatrixSite struct {
	State      string `json:"state"`
	Reason     string `json:"reason"`
	StatusCode int    `json:"status_code,omitempty"`
	LatencyMS  int64  `json:"latency_ms,omitempty"`
}

type matrixClash struct {
	controller *mihomoController
	proxyPort  int
	group      string
	mainGroup  string
	stop       func()
}

type matrixProbeEnv struct {
	openNode  func(context.Context, string, Profile, xrayNode) (*http.Client, func(), error)
	openClash func(context.Context, Config) (*matrixClash, error)
	targets   []siteTarget
	traceURL  string
}

func (a *app) matrixProbeEnv() matrixProbeEnv {
	targets := make([]siteTarget, 0, len(matrixSiteIDs))
	for _, id := range matrixSiteIDs {
		for _, target := range siteTargets {
			if target.id == id {
				targets = append(targets, target)
				break
			}
		}
	}
	return matrixProbeEnv{a.openMatrixNode, a.openMatrixClash, targets, siteTraceURL}
}

func matrixNodeIDs(input []string) ([]string, error) {
	ids := make([]string, 0, matrixNodeLimit)
	for _, id := range input {
		if strings.TrimSpace(id) == "" {
			return nil, errors.New("节点 ID 无效")
		}
		if !slices.Contains(ids, id) {
			ids = append(ids, id)
		}
		if len(ids) > matrixNodeLimit {
			return nil, errors.New("最多可对比 8 个节点")
		}
	}
	if len(ids) == 0 {
		return nil, errors.New("请至少选择一个节点")
	}
	return ids, nil
}

func (a *app) probeNodeMatrix(ctx context.Context, input []string, env matrixProbeEnv) (nodeMatrixResponse, error) {
	ids, err := matrixNodeIDs(input)
	if err != nil {
		return nodeMatrixResponse{}, err
	}
	cfg, _ := a.routing()
	result := nodeMatrixResponse{Engine: cfg.Engine, Sites: matrixSiteIDs, Results: make([]nodeMatrixRow, len(ids))}
	if supportsTUN(cfg.Engine) {
		result.Group = env.probeClash(ctx, cfg, ids, result.Results)
		return result, ctx.Err()
	}
	profiles := make(map[string]Profile, len(ids))
	nodes := make(map[string]xrayNode)
	if cfg.Engine == "xray" {
		for _, node := range a.xrayNodes(cfg) {
			nodes[node.ID] = node
		}
	} else {
		for _, id := range ids {
			if p, ok := cfg.profile(id); ok && !cfg.profileExcluded(p) {
				profiles[id] = p
			}
		}
	}
	var group sync.WaitGroup
	for i, id := range ids {
		group.Go(func() {
			p, node := profiles[id], nodes[id]
			row := &result.Results[i]
			switch {
			case p.ID != "":
				row.ID, row.Name, row.Protocol = id, p.Name, "https"
			case node.ID != "":
				row.ID, row.Name, row.Protocol = id, node.Name, node.Protocol
			default:
				// Unknown IDs can contain arbitrary user input.
				row.Name = "未知节点"
				row.fail("未找到节点")
				return
			}
			if !matrixTakeSlot(ctx, matrixNodeSlots) {
				return
			}
			defer func() { <-matrixNodeSlots }()
			client, stop, err := env.openNode(ctx, cfg.Engine, p, node)
			if err != nil {
				row.fail("无法启动节点探测")
				return
			}
			defer stop()
			env.probeRow(ctx, client, row)
		})
	}
	group.Wait()
	return result, ctx.Err()
}

func matrixTakeSlot(ctx context.Context, slots chan struct{}) bool {
	if ctx.Err() != nil {
		return false
	}
	select {
	case slots <- struct{}{}:
		return true
	case <-ctx.Done():
		return false
	}
}

func (r *nodeMatrixRow) fail(reason string) {
	r.Error = reason
	r.Sites = make(map[string]nodeMatrixSite, len(matrixSiteIDs))
	for _, id := range matrixSiteIDs {
		r.Sites[id] = nodeMatrixSite{State: "error", Reason: reason}
	}
}

func proxyIsMatrixNode(name string, proxy mihomoProxy) bool {
	if len(proxy.All) != 0 || clashDirect(name) || clashReject(name) {
		return false
	}
	switch strings.ToLower(proxy.Type) {
	case "", "direct", "reject", "reject-drop", "block", "dns", "pass", "compatible",
		"selector", "urltest", "url-test", "load-balance", "loadbalance", "fallback", "relay":
		return false
	}
	return true
}

func (env matrixProbeEnv) probeClash(ctx context.Context, cfg Config, ids []string, rows []nodeMatrixRow) string {
	for i := range rows {
		rows[i].Name = "未知节点"
	}
	if !matrixTakeSlot(ctx, matrixClashSlots) {
		return ""
	}
	defer func() { <-matrixClashSlots }()
	core, err := env.openClash(ctx, cfg)
	if err != nil {
		for i := range rows {
			rows[i].fail("无法启动隔离探测内核")
		}
		return ""
	}
	defer core.stop()
	proxies, err := core.controller.proxies(ctx)
	members := proxies[core.group].All
	for i, id := range ids {
		if ctx.Err() != nil {
			break
		}
		row := &rows[i]
		if err != nil {
			row.fail("无法读取隔离内核的节点列表")
			continue
		}
		if proxy := proxies[id]; !slices.Contains(members, id) || !proxyIsMatrixNode(id, proxy) {
			row.fail("未找到可检测的真实节点")
			continue
		}
		row.ID, row.Name, row.Protocol = id, id, proxies[id].Type
		if err := core.controller.selectProxy(ctx, core.group, id); err != nil {
			row.fail("隔离内核无法切换到此节点")
			continue
		}
		client := siteProbeClient(core.proxyPort)
		env.probeRow(ctx, client, row)
		client.CloseIdleConnections()
	}
	return core.mainGroup
}

func (env matrixProbeEnv) probeRow(ctx context.Context, client *http.Client, row *nodeMatrixRow) {
	results := make([]nodeMatrixSite, len(env.targets))
	var work sync.WaitGroup
	for i, target := range env.targets {
		work.Go(func() { results[i] = probeMatrixSite(ctx, client, target) })
	}
	work.Go(func() { row.Region = probeMatrixRegion(ctx, client, env.traceURL) })
	work.Wait()

	row.Sites = make(map[string]nodeMatrixSite, len(results))
	reached := false
	for i, target := range env.targets {
		result := results[i]
		row.Sites[target.id] = result
		if result.StatusCode != 0 {
			reached = true
		}
		// Use the fixed Google connectivity check as the comparable row latency.
		if target.id == "google" && result.State == "ok" {
			row.DelayMS = result.LatencyMS
		}
	}
	if !reached && row.Region == "" {
		row.Error = "未获得站点响应"
	}
}

func probeMatrixSite(ctx context.Context, client *http.Client, target siteTarget) nodeMatrixSite {
	ctx, cancel := context.WithTimeout(ctx, siteProbeTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, target.url, nil)
	if err != nil {
		return nodeMatrixSite{State: "error", Reason: "无法发起检测"}
	}
	start := time.Now()
	res, err := client.Do(req)
	result := nodeMatrixSite{LatencyMS: max(1, time.Since(start).Milliseconds())}
	if err != nil {
		result.State, result.Reason = "error", "连接失败"
		var timeout net.Error
		if errors.As(err, &timeout) && timeout.Timeout() {
			result.Reason = "超时"
		}
		return result
	}
	defer res.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(res.Body, siteProbeBody))
	result.StatusCode = res.StatusCode
	result.State, result.Reason = classifySiteResponse(target.id, res.StatusCode, res.Header, string(body))
	return result
}

func probeMatrixRegion(ctx context.Context, client *http.Client, endpoint string) string {
	body := siteExitBody(ctx, client, endpoint, 1500*time.Millisecond)
	for line := range strings.SplitSeq(string(body), "\n") {
		if value, ok := strings.CutPrefix(strings.TrimSpace(line), "loc="); ok &&
			len(value) == 2 && value[0] >= 'A' && value[0] <= 'Z' && value[1] >= 'A' && value[1] <= 'Z' {
			return value
		}
	}
	return ""
}

func (a *app) openMatrixNode(ctx context.Context, engine string, p Profile, node xrayNode) (*http.Client, func(), error) {
	if engine == "https" {
		client := siteProbeClient(0)
		transport := client.Transport.(*http.Transport)
		transport.Proxy = nil
		transport.DialContext = func(dialCtx context.Context, _, address string) (net.Conn, error) {
			dialCtx, cancel := context.WithCancel(dialCtx)
			defer cancel()
			stop := context.AfterFunc(ctx, cancel)
			defer stop()
			conn, _, err := upstreamConnect(dialCtx, p, address)
			return conn, err
		}
		return client, client.CloseIdleConnections, nil
	}
	listeners, err := reservePorts(0, 0)
	if err != nil {
		return nil, nil, err
	}
	defer closeListeners(listeners)
	cfg := defaults()
	cfg.Mode, cfg.HTTPPort, cfg.SOCKSPort = "global", listenerPort(listeners[0]), listenerPort(listeners[1])
	body, err := xrayRuntimeJSON(cfg, rules{}, node, "")
	if err != nil {
		return nil, nil, err
	}
	stop, err := a.startMatrixCore(ctx, "xray", body, listeners, func(readyCtx context.Context) bool {
		return listenerReady(readyCtx, cfg.HTTPPort)
	})
	if err != nil {
		return nil, nil, err
	}
	client := siteProbeClient(cfg.HTTPPort)
	return client, func() {
		client.CloseIdleConnections()
		stop()
	}, nil
}

func (a *app) openMatrixClash(ctx context.Context, cfg Config) (*matrixClash, error) {
	body, err := a.readClashFeed(cfg.Engine, cfg.clashFeed(cfg.Engine))
	if err != nil {
		return nil, err
	}
	listeners, err := reservePorts(0, 0, 0)
	if err != nil {
		return nil, err
	}
	defer closeListeners(listeners)
	address := listeners[2].Addr().String()
	secret := hex.EncodeToString(randBytes(32))
	isolated := defaults()
	isolated.Mode, isolated.Engine = "global", cfg.Engine
	isolated.HTTPPort, isolated.SOCKSPort = listenerPort(listeners[0]), listenerPort(listeners[1])
	generated, group, main, err := matrixClashConfig(body, cfg, isolated, address, secret)
	if err != nil {
		return nil, err
	}
	controller := newMihomoController(address, secret)
	stop, err := a.startMatrixCore(ctx, cfg.Engine, generated, listeners, func(readyCtx context.Context) bool {
		probeCtx, cancel := context.WithTimeout(readyCtx, 350*time.Millisecond)
		defer cancel()
		return controller.request(probeCtx, http.MethodGet, "/configs", nil, nil) == nil && listenerReady(probeCtx, isolated.HTTPPort)
	})
	if err != nil {
		controller.client.CloseIdleConnections()
		return nil, err
	}
	return &matrixClash{
		controller: controller, proxyPort: isolated.HTTPPort, group: group, mainGroup: main,
		stop: func() {
			controller.client.CloseIdleConnections()
			stop()
		},
	}, nil
}

func matrixClashConfig(body []byte, cfg, isolated Config, address, secret string) ([]byte, string, string, error) {
	if cfg.Engine == "singbox" {
		return matrixSingboxConfig(body, isolated, address, secret)
	}
	imported, err := readMihomoYAML(body)
	if err != nil {
		return nil, "", "", err
	}
	main := mihomoProxyTarget(imported)
	if cfg.Mode == "global" {
		main = "GLOBAL"
	}
	// Reuse the safe listener/provider configuration, while leaving subscription
	// rules and rule providers out of the isolated global-mode instance.
	delete(imported, "rules")
	delete(imported, "rule-providers")
	delete(imported, "sub-rules")
	imported["rules"] = []string{"MATCH,DIRECT"}
	raw, err := yaml.Marshal(imported)
	if err != nil {
		return nil, "", "", err
	}
	generated, err := mihomoRuntimeYAML(raw, isolated, address, secret)
	if err != nil {
		return nil, "", "", err
	}
	config, err := readMihomoYAML(generated)
	if err != nil {
		return nil, "", "", err
	}
	config["profile"] = map[string]any{"store-selected": false, "store-fake-ip": false}
	config["log-level"] = "silent"
	generated, err = yaml.Marshal(config)
	return generated, "GLOBAL", main, err
}

func matrixSingboxConfig(body []byte, isolated Config, address, secret string) ([]byte, string, string, error) {
	config, err := readSingboxJSON(body)
	if err != nil {
		return nil, "", "", err
	}
	outbounds := config["outbounds"].([]any)
	first, _ := outbounds[0].(map[string]any)
	route, _ := config["route"].(map[string]any)
	primary := stringField(route, "final")
	if primary == "" {
		primary = stringField(first, "tag")
	}
	tags := make(map[string]string)
	var members []string
	for _, key := range []string{"outbounds", "endpoints"} {
		items, _ := config[key].([]any)
		for _, item := range items {
			entry, _ := item.(map[string]any)
			tag, kind := stringField(entry, "tag"), stringField(entry, "type")
			tags[tag] = kind
			if tag != "" && proxyIsMatrixNode(tag, mihomoProxy{Type: kind}) {
				members = append(members, tag)
			}
			if key == "endpoints" && kind == "wireguard" {
				entry["system"] = false
			}
		}
	}
	if _, exists := tags["节点选择"]; exists {
		primary = "节点选择"
	}
	if tags[primary] != "selector" {
		primary = ""
	}
	if len(members) == 0 {
		return nil, "", "", errors.New("没有可检测的 sing-box 出站节点")
	}
	group := "flyxmesh-matrix"
	for {
		if _, exists := tags[group]; !exists {
			break
		}
		group += "-"
	}
	config["outbounds"] = append(outbounds, map[string]any{
		"type": "selector", "tag": group, "outbounds": members, "interrupt_exist_connections": true,
	})
	config["inbounds"] = []map[string]any{
		{"type": "http", "tag": "http-in", "listen": "127.0.0.1", "listen_port": isolated.HTTPPort},
	}
	config["log"] = map[string]any{"disabled": true}
	config["experimental"] = map[string]any{
		"clash_api":  map[string]any{"external_controller": address, "secret": secret, "default_mode": "global"},
		"cache_file": map[string]any{"enabled": false},
	}
	config["dns"] = map[string]any{
		"servers": []map[string]any{{"type": "local", "tag": "dns-local"}}, "final": "dns-local",
	}
	config["route"] = map[string]any{"final": group, "default_domain_resolver": "dns-local"}
	delete(config, "ntp")
	generated, err := json.Marshal(config)
	return generated, group, primary, err
}

func (a *app) startMatrixCore(ctx context.Context, engine string, body []byte, listeners []net.Listener, ready func(context.Context) bool) (func(), error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	exe, err := a.coreBinary(engine)
	if err != nil {
		return nil, err
	}
	home, err := os.MkdirTemp(filepath.Dir(a.path), ".node-matrix-")
	if err != nil {
		return nil, err
	}
	configPath := filepath.Join(home, "config.json")
	args := []string{"run", "-config", configPath}
	switch engine {
	case "mihomo":
		configPath = filepath.Join(home, "config.yaml")
		args = []string{"-d", home, "-f", configPath}
	case "singbox":
		args = []string{"run", "-D", home, "-c", configPath}
	}
	if err := writeFile(configPath, body); err != nil {
		os.RemoveAll(home)
		return nil, err
	}
	closeListeners(listeners)
	start := startCoreProcess
	if engine == "xray" {
		start = a.startXrayProcess
	}
	process, err := start(exe, home, args...)
	if err != nil {
		os.RemoveAll(home)
		return nil, err
	}
	stop := func() {
		process.stop()
		_ = os.RemoveAll(home)
	}
	if err := awaitCore(ctx, engine, process, ready); err != nil {
		stop()
		return nil, err
	}
	return stop, nil
}
