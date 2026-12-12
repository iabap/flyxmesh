package handler

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"go-backend/internal/http/response"
	"go-backend/internal/kernel"
	"go-backend/internal/store/model"
)

func (h *Handler) resolveRouting(p subPipeline) (*kernel.SubscriptionRouting, error) {
	if !p.Rules {
		return nil, nil
	}
	var routing kernel.SubscriptionRouting
	switch {
	case p.RoutingProfileID > 0:
		profile, err := h.repo.RoutingProfile(p.RoutingProfileID)
		if err != nil || json.Unmarshal([]byte(profile.Config), &routing) != nil {
			return nil, errText("共享分流方案不存在或内容无效")
		}
	case p.Routing != nil:
		routing = *p.Routing
	default:
		return nil, nil
	}
	ids := routing.LibraryIDs()
	if len(ids) > 4 {
		return nil, errText("每个方案最多引用 4 个规则库，含 GFW 名单")
	}
	snapshots := map[int64]kernel.LibrarySnapshot{}
	for _, id := range ids {
		if id <= 0 {
			return nil, errText("请先选择规则库")
		}
		row, err := h.repo.RuleLibrary(id)
		if err != nil || row.Count <= 0 {
			return nil, errText("所选规则库缺失或没有可用版本")
		}
		snapshots[id] = kernel.LibrarySnapshot{Name: row.Name, Content: row.Content}
	}
	routing.BindLibraries(snapshots)
	return &routing, nil
}

func (h *Handler) validateRouting(p subPipeline) error {
	if p.Routing == nil && p.RoutingProfileID == 0 {
		return nil
	}
	// A disabled subscription can retain its draft. Keep those references
	// valid too, so re-enabling cannot unexpectedly lose a policy.
	if !p.Rules && p.RoutingProfileID == 0 && len(p.Routing.LibraryIDs()) == 0 {
		return nil
	}
	p.Rules = true
	routing, err := h.resolveRouting(p)
	if err != nil {
		return err
	}
	return (kernel.SubOptions{Rules: true, Routing: routing}).Validate()
}

func (h *Handler) saveSubscriptionRouting(s *model.Subscription, p subPipeline) error {
	h.routingMu.RLock()
	defer h.routingMu.RUnlock()
	if err := h.validateRouting(p); err != nil {
		return err
	}
	return h.repo.SaveSubscription(s)
}

type routingProfileView struct {
	ID          int64                      `json:"id"`
	Name        string                     `json:"name"`
	Routing     kernel.SubscriptionRouting `json:"routing"`
	UpdatedTime int64                      `json:"updatedTime"`
	Used        int                        `json:"used"`
}

type routingLibraryView struct {
	ID            int64  `json:"id"`
	Name          string `json:"name"`
	Host          string `json:"host"`
	Format        string `json:"format"`
	IntervalHours int    `json:"intervalHours"`
	Count         int    `json:"count"`
	UpdatedTime   int64  `json:"updatedTime"`
	LastFetch     int64  `json:"lastFetch"`
	LastError     string `json:"lastError"`
	Used          int    `json:"used"`
}

func (h *Handler) routingUsage() ([]routingProfileView, map[int64]int, error) {
	subs, err := h.repo.ListSubscriptions()
	if err != nil {
		return nil, nil, err
	}
	profiles, err := h.repo.RoutingProfiles()
	if err != nil {
		return nil, nil, err
	}
	libraryUse, profileUse := map[int64]int{}, map[int64]int{}
	count := func(r *kernel.SubscriptionRouting) {
		if r != nil {
			for _, id := range r.LibraryIDs() {
				libraryUse[id]++
			}
		}
	}
	for _, sub := range subs {
		p := parsePipeline(sub.Options)
		if p.RoutingProfileID > 0 {
			profileUse[p.RoutingProfileID]++
		} else {
			count(p.Routing)
		}
	}
	out := make([]routingProfileView, 0, len(profiles))
	for _, row := range profiles {
		v := routingProfileView{ID: row.ID, Name: row.Name, UpdatedTime: row.UpdatedTime, Used: profileUse[row.ID]}
		if json.Unmarshal([]byte(row.Config), &v.Routing) != nil {
			return nil, nil, errText("无法读取分流方案")
		}
		count(&v.Routing)
		out = append(out, v)
	}
	return out, libraryUse, nil
}

func (h *Handler) routingList(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	profiles, used, err := h.routingUsage()
	if err != nil {
		response.WriteJSON(w, response.ErrDefault("读取分流方案失败"))
		return
	}
	rows, err := h.repo.RuleLibraries()
	if err != nil {
		response.WriteJSON(w, response.ErrDefault("读取规则库失败"))
		return
	}
	libs := make([]routingLibraryView, 0, len(rows))
	for _, row := range rows {
		v := routingLibraryView{ID: row.ID, Name: row.Name, Format: row.Format, IntervalHours: row.IntervalHours, Count: row.Count, UpdatedTime: row.UpdatedTime, LastFetch: row.LastFetch, LastError: row.LastError, Used: used[row.ID]}
		if u, err := url.Parse(row.URL); err == nil {
			v.Host = u.Hostname()
		}
		libs = append(libs, v)
	}
	response.WriteJSON(w, response.OK(map[string]any{"profiles": profiles, "libraries": libs}))
}

func routingNameValid(name string) bool {
	return name != "" && utf8.RuneCountInString(name) <= 100 && strings.IndexFunc(name, unicode.IsControl) < 0
}

func (h *Handler) routingProfileSave(w http.ResponseWriter, r *http.Request) {
	var req struct {
		ID      int64                      `json:"id"`
		Name    string                     `json:"name"`
		Routing kernel.SubscriptionRouting `json:"routing"`
	}
	if r.Method != http.MethodPost || decodeJSON(r.Body, &req) != nil || req.ID < 0 {
		response.WriteJSON(w, response.ErrDefault("请求参数错误"))
		return
	}
	req.Name = strings.TrimSpace(req.Name)
	if !routingNameValid(req.Name) {
		response.WriteJSON(w, response.ErrDefault("请填写 1 到 100 字的方案名称"))
		return
	}
	h.routingMu.Lock()
	defer h.routingMu.Unlock()
	if err := h.validateRouting(subPipeline{Rules: true, Routing: &req.Routing}); err != nil {
		response.WriteJSON(w, response.ErrDefault(err.Error()))
		return
	}
	now := time.Now().UnixMilli()
	row := &model.RoutingProfile{CreatedTime: now}
	if req.ID > 0 {
		var err error
		row, err = h.repo.RoutingProfile(req.ID)
		if err != nil {
			response.WriteJSON(w, response.ErrDefault("分流方案不存在"))
			return
		}
	}
	raw, _ := json.Marshal(req.Routing)
	row.Name, row.Config, row.UpdatedTime = req.Name, string(raw), now
	if h.repo.SaveRoutingProfile(row) != nil {
		response.WriteJSON(w, response.ErrDefault("保存方案失败，请检查名称是否重复"))
		return
	}
	response.WriteJSON(w, response.OK(map[string]int64{"id": row.ID}))
}

func routingRequestID(w http.ResponseWriter, r *http.Request) int64 {
	var req struct {
		ID int64 `json:"id"`
	}
	if r.Method != http.MethodPost || decodeJSON(r.Body, &req) != nil || req.ID <= 0 {
		response.WriteJSON(w, response.ErrDefault("请求参数错误"))
		return 0
	}
	return req.ID
}

func (h *Handler) routingProfileDelete(w http.ResponseWriter, r *http.Request) {
	id := routingRequestID(w, r)
	if id == 0 {
		return
	}
	h.routingMu.Lock()
	defer h.routingMu.Unlock()
	profiles, _, err := h.routingUsage()
	if err != nil {
		response.WriteJSON(w, response.ErrDefault("无法检查引用"))
		return
	}
	for _, p := range profiles {
		if p.ID == id && p.Used > 0 {
			response.WriteJSON(w, response.ErrDefault("该方案仍有订阅使用，请先解除引用"))
			return
		}
	}
	if h.repo.DeleteRoutingProfile(id) != nil {
		response.WriteJSON(w, response.ErrDefault("删除方案失败"))
		return
	}
	response.WriteJSON(w, response.OK(nil))
}

func (h *Handler) routingLibraryDelete(w http.ResponseWriter, r *http.Request) {
	id := routingRequestID(w, r)
	if id == 0 {
		return
	}
	h.routingMu.Lock()
	defer h.routingMu.Unlock()
	_, used, err := h.routingUsage()
	if err != nil {
		response.WriteJSON(w, response.ErrDefault("无法检查引用"))
		return
	}
	if used[id] > 0 {
		response.WriteJSON(w, response.ErrDefault("该规则库仍在使用，请先解除引用"))
		return
	}
	if h.repo.DeleteRuleLibrary(id) != nil {
		response.WriteJSON(w, response.ErrDefault("删除规则库失败"))
		return
	}
	response.WriteJSON(w, response.OK(nil))
}

func (h *Handler) downloadRoutingLibrary(ctx context.Context, row *model.RuleLibrary) error {
	u, err := url.Parse(row.URL)
	if err != nil || len(row.URL) > 4096 || !(u.Scheme == "http" || u.Scheme == "https") || u.Hostname() == "" || u.User != nil || u.Fragment != "" {
		return errText("请填写有效的 HTTP 或 HTTPS 规则地址，不含用户信息和片段")
	}
	switch row.Format {
	case "clash", "singbox", "text", "srs", "mrs-domain", "mrs-ipcidr":
	default:
		return errText("请指定规则文件格式")
	}
	body, _, err := h.fetchSubscriptionInfo(ctx, row.URL, "")
	if err != nil {
		if errors.Is(err, errFetchLocal) {
			return errText("当前设置禁止拉取内网地址")
		}
		// net/http errors can include a URL and its access token.
		return errText("下载失败，请检查地址、访问权限和网络，文件不能超过 5 MiB")
	}
	format := row.Format
	if format == "srs" || strings.HasPrefix(format, "mrs-") {
		body, err = convertRoutingBinary(ctx, format, body)
		if err != nil {
			return err
		}
		if format == "srs" {
			format = "singbox"
		}
	}
	content, count, err := kernel.ParseRuleLibrary(format, body)
	if err != nil {
		return err
	}
	row.Content, row.Count = content, count
	return nil
}

func (h *Handler) routingLibrarySave(w http.ResponseWriter, r *http.Request) {
	var req struct {
		ID            int64  `json:"id"`
		Name          string `json:"name"`
		URL           string `json:"url"`
		Format        string `json:"format"`
		IntervalHours int    `json:"intervalHours"`
	}
	if r.Method != http.MethodPost || decodeJSON(r.Body, &req) != nil || req.ID < 0 {
		response.WriteJSON(w, response.ErrDefault("请求参数错误"))
		return
	}
	req.Name = strings.TrimSpace(req.Name)
	if !routingNameValid(req.Name) || req.IntervalHours < 0 || req.IntervalHours > 720 {
		response.WriteJSON(w, response.ErrDefault("请填写名称和 0 到 720 小时的更新间隔"))
		return
	}
	row := &model.RuleLibrary{CreatedTime: time.Now().UnixMilli()}
	if req.ID > 0 {
		var err error
		row, err = h.repo.RuleLibrary(req.ID)
		if err != nil {
			response.WriteJSON(w, response.ErrDefault("规则库不存在"))
			return
		}
	}
	previous := row.UpdatedTime
	if value := strings.TrimSpace(req.URL); value != "" {
		row.URL = value
	}
	row.Name, row.Format, row.IntervalHours = req.Name, req.Format, req.IntervalHours
	if err := h.downloadRoutingLibrary(r.Context(), row); err != nil {
		response.WriteJSON(w, response.ErrDefault(err.Error()))
		return
	}
	h.routingMu.Lock()
	defer h.routingMu.Unlock()
	if row.ID > 0 {
		current, err := h.repo.RuleLibrary(row.ID)
		if err != nil || current.UpdatedTime != previous {
			response.WriteJSON(w, response.ErrDefault("规则库已变动，请刷新后重试"))
			return
		}
	}
	row.UpdatedTime = time.Now().UnixMilli()
	row.LastFetch, row.LastError = row.UpdatedTime, ""
	if h.repo.SaveRuleLibrary(row) != nil {
		response.WriteJSON(w, response.ErrDefault("保存规则库失败，请检查名称是否重复"))
		return
	}
	response.WriteJSON(w, response.OK(map[string]int64{"id": row.ID}))
}

func (h *Handler) refreshRuleLibrary(ctx context.Context, row *model.RuleLibrary) error {
	previous := row.LastFetch
	err := h.downloadRoutingLibrary(ctx, row)
	if ctx.Err() != nil {
		return ctx.Err()
	}
	row.LastFetch = max(time.Now().UnixMilli(), previous+1)
	if err != nil {
		row.LastError = err.Error()
	} else {
		row.UpdatedTime, row.LastError = row.LastFetch, ""
	}
	if h.repo.RefreshRuleLibrary(row, previous) != nil {
		return errText("规则库已变动，请刷新后重试")
	}
	return err
}

func (h *Handler) routingLibraryRefresh(w http.ResponseWriter, r *http.Request) {
	id := routingRequestID(w, r)
	if id == 0 {
		return
	}
	row, err := h.repo.RuleLibrary(id)
	if err != nil {
		response.WriteJSON(w, response.ErrDefault("规则库不存在"))
		return
	}
	if err := h.refreshRuleLibrary(r.Context(), row); err != nil {
		response.WriteJSON(w, response.ErrDefault(fmt.Sprintf("%v，保留上次成功的规则", err)))
		return
	}
	response.WriteJSON(w, response.OK(nil))
}

func (h *Handler) refreshDueRuleLibraries(ctx context.Context, now time.Time) {
	rows, err := h.repo.RuleLibraries()
	if err != nil {
		return
	}
	for i := range rows {
		row := &rows[i]
		if ctx.Err() != nil {
			return
		}
		if row.IntervalHours <= 0 || row.IntervalHours > 720 || now.Sub(time.UnixMilli(row.LastFetch)) < time.Duration(row.IntervalHours)*time.Hour {
			continue
		}
		_ = h.refreshRuleLibrary(ctx, row)
	}
}
