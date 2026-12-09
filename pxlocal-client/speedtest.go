package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strings"
	"time"
)

const (
	speedTestLimit   = 8 << 20
	speedTestTimeout = 5 * time.Second
)

var speedTestURL = "https://speed.cloudflare.com/__down?bytes=8388608"
var speedTestSlots = make(chan struct{}, 1)

type speedTestResult struct {
	ID          string  `json:"id"`
	Bytes       int64   `json:"bytes"`
	DurationMS  int64   `json:"duration_ms"`
	BytesPerSec int64   `json:"bytes_per_sec"`
	Mbps        float64 `json:"mbps"`
	Error       string  `json:"error,omitempty"`
}

func (a *app) speedTest(parent context.Context, id string, env matrixProbeEnv) speedTestResult {
	if strings.TrimSpace(id) == "" {
		return speedTestResult{Error: "节点 ID 无效"}
	}
	select {
	case speedTestSlots <- struct{}{}:
		defer func() { <-speedTestSlots }()
	default:
		return speedTestResult{Error: "已有节点正在测带宽，请稍后再试"}
	}

	ctx, cancel := context.WithTimeout(parent, speedTestTimeout)
	defer cancel()
	if ctx.Err() != nil {
		return speedTestResult{Error: "带宽测速已取消"}
	}
	client, stop, err := a.openSpeedTestNode(ctx, id, env)
	if err != nil {
		// Opening a node can encounter errors containing subscription details.
		// Only errors constructed in openSpeedTestNode are returned here.
		return speedTestResult{Error: speedTestError(ctx, err.Error())}
	}
	defer stop()
	return downloadSpeedTest(ctx, parent, client, id, speedTestURL)
}

func (a *app) openSpeedTestNode(ctx context.Context, id string, env matrixProbeEnv) (*http.Client, func(), error) {
	cfg, _ := a.routing()
	if supportsTUN(cfg.Engine) {
		return openClashSpeedTestNode(ctx, cfg, id, env)
	}

	var profile Profile
	var node xrayNode
	if cfg.Engine == "xray" {
		for _, candidate := range a.xrayNodes(cfg) {
			if candidate.ID == id {
				node = candidate
				break
			}
		}
	} else {
		profile, _ = cfg.profile(id)
	}
	if (profile.ID == "" || cfg.profileExcluded(profile)) && node.ID == "" {
		return nil, nil, errors.New("未找到可测速的真实节点")
	}
	client, stop, err := env.openNode(ctx, cfg.Engine, profile, node)
	if err != nil {
		return nil, nil, errors.New("无法建立隔离测速连接")
	}
	return client, stop, nil
}

func openClashSpeedTestNode(ctx context.Context, cfg Config, id string, env matrixProbeEnv) (*http.Client, func(), error) {
	if clashDirect(id) || clashReject(id) {
		return nil, nil, errors.New("未找到可测速的真实节点")
	}
	if !matrixTakeSlot(ctx, matrixClashSlots) {
		return nil, nil, errors.New("无法取得隔离测速通道")
	}
	core, err := env.openClash(ctx, cfg)
	if err != nil {
		<-matrixClashSlots
		return nil, nil, errors.New("无法启动隔离测速内核")
	}
	stop := func() {
		core.stop()
		<-matrixClashSlots
	}
	proxies, err := core.controller.proxies(ctx)
	if err != nil {
		stop()
		return nil, nil, errors.New("无法读取隔离内核的节点列表")
	}
	if !slices.Contains(proxies[core.group].All, id) || !proxyIsMatrixNode(id, proxies[id]) {
		stop()
		return nil, nil, errors.New("未找到可测速的真实节点")
	}
	if err := core.controller.selectProxy(ctx, core.group, id); err != nil {
		stop()
		return nil, nil, errors.New("隔离内核无法切换到此节点")
	}
	client := siteProbeClient(core.proxyPort)
	return client, func() {
		client.CloseIdleConnections()
		stop()
	}, nil
}

func speedTestError(ctx context.Context, fallback string) string {
	switch ctx.Err() {
	case context.Canceled:
		return "带宽测速已取消"
	case context.DeadlineExceeded:
		return "带宽测速超时"
	default:
		return fallback
	}
}

func downloadSpeedTest(ctx, parent context.Context, client *http.Client, id, endpoint string) speedTestResult {
	result := speedTestResult{ID: id}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		result.Error = "无法发起带宽测速"
		return result
	}
	req.Close = true
	res, err := client.Do(req)
	if err != nil {
		result.Error = speedTestError(ctx, "测速下载连接失败")
		return result
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		result.Error = fmt.Sprintf("测速下载返回 HTTP %d", res.StatusCode)
		return result
	}

	// Exclude core startup and connection establishment from transfer time.
	start := time.Now()
	result.Bytes, err = io.Copy(io.Discard, io.LimitReader(res.Body, speedTestLimit))
	elapsed := max(time.Millisecond, time.Since(start))
	result.DurationMS = elapsed.Milliseconds()
	switch {
	case parent.Err() != nil:
		result.Error = "带宽测速已取消"
	case result.Bytes == 0:
		result.Error = speedTestError(ctx, "测速下载未收到数据")
	case err != nil && ctx.Err() != context.DeadlineExceeded:
		result.Error = speedTestError(ctx, "测速下载中断")
	default:
		rate := float64(result.Bytes) / elapsed.Seconds()
		result.BytesPerSec = int64(rate)
		result.Mbps = rate * 8 / 1e6
	}
	return result
}
