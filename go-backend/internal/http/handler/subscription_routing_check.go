package handler

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"time"

	"go-backend/internal/http/response"
	"go-backend/internal/kernel"
	"go-backend/internal/store/model"
	"go-backend/internal/store/repo"
	"gopkg.in/yaml.v3"
)

type routingCheckResult struct {
	Format  string `json:"format"`
	Status  string `json:"status"`
	Message string `json:"message"`
	Bytes   int    `json:"bytes,omitempty"`
}

var routingChecks = make(chan struct{}, 2)

// Only generated built-in profiles reach a checker. API callers cannot
// provide a command, config body, path, flags or environment. Never echo
// process output: it can contain node names, paths and credentials.
func runRoutingCheck(ctx context.Context, format, body string, geo bool) (string, string) {
	var binary string
	switch format {
	case kernel.FormatSingbox:
		binary = "sing-box"
		if !json.Valid([]byte(body)) {
			return "failed", "JSON 格式错误"
		}
	case kernel.FormatClash:
		binary = "mihomo"
		var doc yaml.Node
		if yaml.Unmarshal([]byte(body), &doc) != nil || len(doc.Content) != 1 || doc.Content[0].Kind != yaml.MappingNode {
			return "failed", "YAML 格式错误"
		}
	default:
		return "failed", "不支持该校验格式"
	}
	path, err := exec.LookPath(binary)
	if err != nil || !filepath.IsAbs(path) {
		return "structural", "面板未安装对应内核，仅完成格式检查"
	}
	dir, err := os.MkdirTemp("", "flyx-routing-check-*")
	if err != nil {
		return "failed", "无法创建校验目录"
	}
	defer os.RemoveAll(dir)
	file := filepath.Join(dir, "config")
	if err = os.WriteFile(file, []byte(body), 0600); err != nil {
		return "failed", "无法写入校验文件"
	}
	args := []string{"check", "-c", file}
	if format == kernel.FormatClash {
		if geo {
			// Mihomo otherwise downloads MMDB during -t. Keep validation
			// independent of (and invisible to) remote geodata providers.
			if !copyCheckerGeoIP(dir) {
				return "structural", "DNS 回退需要本地 GeoIP 数据，仅完成格式检查"
			}
		}
		args = []string{"-t", "-d", dir, "-f", file}
	}
	ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	if err := runRoutingTool(ctx, dir, path, args...); err != nil {
		if ctx.Err() != nil {
			return "failed", "内核检查超时或已取消"
		}
		return "failed", "内核拒绝了生成的配置，请检查内核版本、节点协议和高级选项"
	}
	return "passed", "内核配置检查通过"
}

func copyCheckerGeoIP(dir string) bool {
	file := os.Getenv("FLYX_MIHOMO_MMDB")
	if !filepath.IsAbs(file) {
		return false
	}
	src, err := os.Open(file)
	if err != nil {
		return false
	}
	defer src.Close()
	stat, err := src.Stat()
	if err != nil || !stat.Mode().IsRegular() || stat.Size() == 0 || stat.Size() > 128<<20 {
		return false
	}
	dst, err := os.OpenFile(filepath.Join(dir, "geoip.metadb"), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return false
	}
	_, err = io.CopyN(dst, src, stat.Size())
	return dst.Close() == nil && err == nil
}

// A policy being edited on its own uses an inert documentation IP. From
// the subscription editor, render with its actual groups and a fresh set
// of placeholder subscriber credentials. No content is sent to the caller.
func (h *Handler) subscriptionRoutingCheck(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Routing      *kernel.SubscriptionRouting `json:"routing"`
		ProfileID    int64                       `json:"profileId"`
		Subscription *subscriptionRequest        `json:"subscription"`
	}
	if r.Method != http.MethodPost || decodeJSON(r.Body, &req) != nil {
		response.WriteJSON(w, response.ErrDefault("请求参数错误"))
		return
	}
	select {
	case routingChecks <- struct{}{}:
		defer func() { <-routingChecks }()
	default:
		response.WriteJSON(w, response.ErrDefault("校验繁忙，请稍后重试"))
		return
	}
	p := subPipeline{Rules: true, Routing: req.Routing, RoutingProfileID: req.ProfileID}
	sample := req.Subscription == nil
	endpoints := []kernel.Endpoint{{Name: "US Sample", Host: "192.0.2.1", Port: 8388, Inbound: kernel.Inbound{Protocol: kernel.ProtocolShadowsocks, Settings: kernel.Settings{Method: "aes-256-gcm", Password: "sample"}}}}
	if s := req.Subscription; s != nil {
		c, err := h.loadSubContext()
		if err != nil {
			response.WriteJSON(w, response.ErrDefault("无法读取节点组"))
			return
		}
		s.Name = "preview"
		if err = s.validate(c); err != nil {
			response.WriteJSON(w, response.ErrDefault(err.Error()))
			return
		}
		p = s.Options
		if err = h.checkPipelineTemplates(p); err != nil {
			response.WriteJSON(w, response.ErrDefault(err.Error()))
			return
		}
		draft := &model.Subscription{Kind: s.Kind, GroupIDs: repo.FormatGroupIDs(s.GroupIDs), Enabled: 1, UUID: "00000000-0000-4000-8000-000000000000", Password: "preview"}
		if s.MaxOnlineIPs != nil {
			draft.MaxOnlineIPs = *s.MaxOnlineIPs
		}
		if s.Enabled != nil {
			draft.Enabled = boolToInt(*s.Enabled)
		}
		endpoints = h.subNodes(c, draft)
		if len(endpoints) == 0 {
			response.WriteJSON(w, response.ErrDefault("所选节点组没有可用节点"))
			return
		}
	}
	opts := h.subOptions(p)
	routing, err := h.resolveRouting(p)
	if err != nil {
		response.WriteJSON(w, response.ErrDefault(err.Error()))
		return
	}
	if routing == nil {
		response.WriteJSON(w, response.ErrDefault("请先选择分流方案"))
		return
	}
	opts.Routing = routing
	opts.RuleSetMirror = h.githubProxyURL()
	opts.ControllerSecret = randomHex(16)
	if err = opts.Validate(); err != nil {
		response.WriteJSON(w, response.ErrDefault(err.Error()))
		return
	}
	var results []routingCheckResult
	for _, format := range []string{kernel.FormatSingbox, kernel.FormatClash} {
		v := routingCheckResult{Format: format}
		if kernel.SubscriptionTemplateSlot(format, opts) != "" {
			v.Status, v.Message = "template", "已选模板优先，请在模板页校验"
		} else {
			opts.SingboxSnell = true
			body, _, err := kernel.Subscription(format, endpoints, opts)
			switch {
			case err != nil:
				v.Status, v.Message = "failed", "生成配置失败"
			case len(body) > 8<<20:
				v.Status, v.Message = "failed", "配置超过桌面端的 8 MiB 限制"
			default:
				v.Bytes = len(body)
				v.Status, v.Message = runRoutingCheck(r.Context(), format, body, routing.Mode == "smart" && !routing.InlineOnly && (routing.ResolveCN || routing.ParallelDNS))
			}
		}
		results = append(results, v)
	}
	response.WriteJSON(w, response.OK(map[string]any{"sample": sample, "nodes": len(endpoints), "results": results}))
}
