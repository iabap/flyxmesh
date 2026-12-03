package handler

import (
	"context"
	"fmt"
	"net/http"
	"strings"
	"time"

	"go-backend/internal/http/response"
	"go-backend/internal/static_proxy"
	"go-backend/internal/store/model"
	"go-backend/internal/store/repo"
)

const maxStaticProxyBatchProbe = 100

type staticProxyView struct {
	ID            int64    `json:"id"`
	Name          string   `json:"name"`
	Protocol      string   `json:"protocol"`
	Host          string   `json:"host"`
	Port          int      `json:"port"`
	Username      string   `json:"username"`
	HasPassword   bool     `json:"hasPassword"`
	UDPEnabled    bool     `json:"udpEnabled"`
	CountryCode   string   `json:"countryCode"`
	Region        string   `json:"region"`
	Tags          []string `json:"tags"`
	ExitIP        string   `json:"exitIp"`
	LatencyMs     *int64   `json:"latencyMs"`
	Status        string   `json:"status"`
	ProbeReason   string   `json:"probeReason"`
	LastCheckedAt *int64   `json:"lastCheckedAt"`
	ExpiresAt     *int64   `json:"expiresAt"`
	Expired       bool     `json:"expired"`
	Remark        string   `json:"remark"`
	Enabled       bool     `json:"enabled"`
	BindingCount  int64    `json:"bindingCount"`
	Revision      int64    `json:"revision"`
	CreatedAt     int64    `json:"createdAt"`
	UpdatedAt     int64    `json:"updatedAt"`
}

func toStaticProxyView(p model.StaticProxy, bindingCount int64, nowMs int64) staticProxyView {
	return staticProxyView{
		ID:            p.ID,
		Name:          p.Name,
		Protocol:      p.Protocol,
		Host:          p.Host,
		Port:          p.Port,
		Username:      p.Username,
		HasPassword:   p.PasswordCiphertext != "",
		UDPEnabled:    p.UDPEnabled,
		CountryCode:   p.CountryCode,
		Region:        p.Region,
		Tags:          static_proxy.ParseTags(p.Tags),
		ExitIP:        p.ExitIP,
		LatencyMs:     p.LatencyMs,
		Status:        p.Status,
		ProbeReason:   p.ProbeReason,
		LastCheckedAt: p.LastCheckedAt,
		ExpiresAt:     p.ExpiresAt,
		Expired:       static_proxy.IsProxyExpired(&p, nowMs),
		Remark:        p.Remark,
		Enabled:       p.Enabled,
		BindingCount:  bindingCount,
		Revision:      p.Revision,
		CreatedAt:     p.CreatedAt,
		UpdatedAt:     p.UpdatedAt,
	}
}

func (h *Handler) staticProxyList(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	var req struct {
		Query       string `json:"query"`
		Status      string `json:"status"`
		Protocol    string `json:"protocol"`
		CountryCode string `json:"countryCode"`
		Enabled     *bool  `json:"enabled"`
		Page        int    `json:"page"`
		PageSize    int    `json:"pageSize"`
	}
	_ = decodeJSON(r.Body, &req)
	rows, total, err := h.repo.ListStaticProxies(repo.StaticProxyListFilter{
		Query:       req.Query,
		Status:      req.Status,
		Protocol:    req.Protocol,
		CountryCode: req.CountryCode,
		Enabled:     req.Enabled,
		Page:        req.Page,
		PageSize:    req.PageSize,
	})
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	counts, err := h.repo.CountStaticProxyBindingsByProxy()
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	nowMs := time.Now().UnixMilli()
	items := make([]staticProxyView, 0, len(rows))
	for _, row := range rows {
		items = append(items, toStaticProxyView(row, counts[row.ID], nowMs))
	}
	response.WriteJSON(w, response.OK(map[string]interface{}{
		"items": items,
		"total": total,
	}))
}

func (h *Handler) staticProxyGet(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	id := idFromBody(r, w)
	if id <= 0 {
		return
	}
	row, err := h.repo.GetStaticProxy(id)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if row == nil {
		response.WriteJSON(w, response.ErrDefault("静态 IP 记录不存在"))
		return
	}
	counts, _ := h.repo.CountStaticProxyBindingsByProxy()
	response.WriteJSON(w, response.OK(toStaticProxyView(*row, counts[row.ID], time.Now().UnixMilli())))
}

type staticProxyMutationRequest struct {
	ID            int64    `json:"id"`
	Name          string   `json:"name"`
	Protocol      string   `json:"protocol"`
	Host          string   `json:"host"`
	Port          int      `json:"port"`
	Username      string   `json:"username"`
	Password      string   `json:"password"`
	ClearPassword bool     `json:"clearPassword"`
	UDPEnabled    bool     `json:"udpEnabled"`
	CountryCode   string   `json:"countryCode"`
	Region        string   `json:"region"`
	Tags          []string `json:"tags"`
	ExpiresAt     *int64   `json:"expiresAt"`
	Remark        string   `json:"remark"`
	Enabled       *bool    `json:"enabled"`
}

func (h *Handler) staticProxyCreate(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	var req staticProxyMutationRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		response.WriteJSON(w, response.ErrDefault("请求参数错误"))
		return
	}
	name, proto, host, udpEnabled, err := static_proxy.ValidateStaticProxyInput(req.Name, req.Protocol, req.Host, req.Port, req.UDPEnabled)
	if err != nil {
		response.WriteJSON(w, response.ErrDefault(err.Error()))
		return
	}
	box, err := h.staticProxySecretBox()
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	cipherPass, err := box.Encrypt(req.Password)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	enabled := true
	if req.Enabled != nil {
		enabled = *req.Enabled
	}
	var expiresAt *int64
	if req.ExpiresAt != nil && *req.ExpiresAt > 0 {
		v := *req.ExpiresAt
		expiresAt = &v
	}
	now := time.Now().UnixMilli()
	row := &model.StaticProxy{
		Name:               name,
		Protocol:           proto,
		Host:               host,
		Port:               req.Port,
		Username:           strings.TrimSpace(req.Username),
		PasswordCiphertext: cipherPass,
		UDPEnabled:         udpEnabled,
		CountryCode:        static_proxy.NormalizeCountryCode(req.CountryCode),
		Region:             strings.TrimSpace(req.Region),
		Tags:               static_proxy.MarshalTags(req.Tags),
		Status:             model.StaticProxyStatusUnknown,
		ExpiresAt:          expiresAt,
		Remark:             strings.TrimSpace(req.Remark),
		Enabled:            enabled,
		Revision:           1,
		CreatedAt:          now,
		UpdatedAt:          now,
	}
	if err := h.repo.CreateStaticProxy(row); err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	response.WriteJSON(w, response.OK(toStaticProxyView(*row, 0, now)))
}

func (h *Handler) staticProxyUpdate(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	var req staticProxyMutationRequest
	if err := decodeJSON(r.Body, &req); err != nil || req.ID <= 0 {
		response.WriteJSON(w, response.ErrDefault("请求参数错误"))
		return
	}
	existing, err := h.repo.GetStaticProxy(req.ID)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if existing == nil {
		response.WriteJSON(w, response.ErrDefault("静态 IP 记录不存在"))
		return
	}
	name, proto, host, udpEnabled, err := static_proxy.ValidateStaticProxyInput(req.Name, req.Protocol, req.Host, req.Port, req.UDPEnabled)
	if err != nil {
		response.WriteJSON(w, response.ErrDefault(err.Error()))
		return
	}
	box, err := h.staticProxySecretBox()
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	cipherPass := existing.PasswordCiphertext
	passChanged := false
	if req.ClearPassword {
		cipherPass = ""
		passChanged = existing.PasswordCiphertext != ""
	} else if req.Password != "" {
		cipherPass, err = box.Encrypt(req.Password)
		if err != nil {
			response.WriteJSON(w, response.Err(-2, err.Error()))
			return
		}
		passChanged = true
	}

	enabled := existing.Enabled
	if req.Enabled != nil {
		enabled = *req.Enabled
	}
	var expiresAt *int64
	if req.ExpiresAt != nil {
		if *req.ExpiresAt > 0 {
			v := *req.ExpiresAt
			expiresAt = &v
		}
	} else {
		expiresAt = existing.ExpiresAt
	}

	connectionChanged := existing.Protocol != proto ||
		existing.Host != host ||
		existing.Port != req.Port ||
		existing.Username != strings.TrimSpace(req.Username) ||
		passChanged
	configChanged := connectionChanged ||
		existing.UDPEnabled != udpEnabled ||
		existing.Enabled != enabled ||
		!equalInt64Ptr(existing.ExpiresAt, expiresAt)

	now := time.Now().UnixMilli()
	existing.Name = name
	existing.Protocol = proto
	existing.Host = host
	existing.Port = req.Port
	existing.Username = strings.TrimSpace(req.Username)
	existing.PasswordCiphertext = cipherPass
	existing.UDPEnabled = udpEnabled
	existing.CountryCode = static_proxy.NormalizeCountryCode(req.CountryCode)
	existing.Region = strings.TrimSpace(req.Region)
	existing.Tags = static_proxy.MarshalTags(req.Tags)
	existing.ExpiresAt = expiresAt
	existing.Remark = strings.TrimSpace(req.Remark)
	existing.Enabled = enabled
	kernelIDs, err := h.repo.UpdateStaticProxyTx(existing, configChanged, connectionChanged, now)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	syncWarnings := h.syncStaticProxyKernels(kernelIDs)
	current, err := h.repo.GetStaticProxy(existing.ID)
	if err != nil || current == nil {
		response.WriteJSON(w, response.ErrDefault("无法读取更新后的静态 IP 记录"))
		return
	}
	existing = current
	counts, _ := h.repo.CountStaticProxyBindingsByProxy()
	view := toStaticProxyView(*existing, counts[existing.ID], now)
	if len(syncWarnings) > 0 {
		response.WriteJSON(w, response.R{
			Code: 0,
			Msg:  "已保存，但部分节点同步失败：" + strings.Join(syncWarnings, "；"),
			Data: view,
			TS:   now,
		})
		return
	}
	response.WriteJSON(w, response.OK(view))
}

func (h *Handler) staticProxyDelete(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	id := idFromBody(r, w)
	if id <= 0 {
		return
	}
	row, err := h.repo.GetStaticProxy(id)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if row == nil {
		response.WriteJSON(w, response.ErrDefault("静态 IP 记录不存在"))
		return
	}
	bindingCount, err := h.repo.DeleteStaticProxyIfUnused(id)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if bindingCount > 0 {
		response.WriteJSON(w, response.ErrDefault(fmt.Sprintf("该静态 IP 仍被 %d 个组合引用，请先热换绑或删除相关组合", bindingCount)))
		return
	}
	response.WriteJSON(w, response.OKEmpty())
}

type staticProxyImportRequest struct {
	Text            string   `json:"text"`
	DefaultProtocol string   `json:"defaultProtocol"`
	RemarkSeparator string   `json:"remarkSeparator"`
	CountryCode     string   `json:"countryCode"`
	Region          string   `json:"region"`
	Tags            []string `json:"tags"`
	UDPEnabled      bool     `json:"udpEnabled"`
	ExpiresAt       *int64   `json:"expiresAt"`
	Enabled         *bool    `json:"enabled"`
}

func (h *Handler) staticProxyImportPreview(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	var req staticProxyImportRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		response.WriteJSON(w, response.ErrDefault("请求参数错误"))
		return
	}
	preview := static_proxy.ParseImportLines(req.Text, static_proxy.ImportOptions{
		DefaultProtocol: req.DefaultProtocol,
		RemarkSeparator: req.RemarkSeparator,
	})
	response.WriteJSON(w, response.OK(preview))
}

func (h *Handler) staticProxyImport(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	var req staticProxyImportRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		response.WriteJSON(w, response.ErrDefault("请求参数错误"))
		return
	}
	preview := static_proxy.ParseImportLines(req.Text, static_proxy.ImportOptions{
		DefaultProtocol: req.DefaultProtocol,
		RemarkSeparator: req.RemarkSeparator,
	})
	if preview.ValidCount == 0 {
		response.WriteJSON(w, response.ErrDefault("没有可导入的有效代理记录"))
		return
	}
	box, err := h.staticProxySecretBox()
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	enabled := true
	if req.Enabled != nil {
		enabled = *req.Enabled
	}
	var expiresAt *int64
	if req.ExpiresAt != nil && *req.ExpiresAt > 0 {
		v := *req.ExpiresAt
		expiresAt = &v
	}
	cc := static_proxy.NormalizeCountryCode(req.CountryCode)
	region := strings.TrimSpace(req.Region)
	tagsJSON := static_proxy.MarshalTags(req.Tags)
	now := time.Now().UnixMilli()

	toCreate := make([]*model.StaticProxy, 0, preview.ValidCount)
	for _, entry := range preview.Items {
		if !entry.Valid {
			continue
		}
		cipherPass, err := box.Encrypt(entry.Password)
		if err != nil {
			response.WriteJSON(w, response.Err(-2, err.Error()))
			return
		}
		udp := req.UDPEnabled && entry.Protocol == model.StaticProxyProtocolSOCKS5
		toCreate = append(toCreate, &model.StaticProxy{
			Name:               entry.Name,
			Protocol:           entry.Protocol,
			Host:               entry.Host,
			Port:               entry.Port,
			Username:           entry.Username,
			PasswordCiphertext: cipherPass,
			UDPEnabled:         udp,
			CountryCode:        cc,
			Region:             region,
			Tags:               tagsJSON,
			Status:             model.StaticProxyStatusUnknown,
			ExpiresAt:          expiresAt,
			Remark:             entry.Remark,
			Enabled:            enabled,
			Revision:           1,
			CreatedAt:          now,
			UpdatedAt:          now,
		})
	}
	if err := h.repo.CreateStaticProxiesTx(toCreate); err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	createdIDs := make([]int64, 0, len(toCreate))
	for _, item := range toCreate {
		createdIDs = append(createdIDs, item.ID)
	}
	response.WriteJSON(w, response.OK(map[string]interface{}{
		"createdCount": len(toCreate),
		"skippedCount": preview.InvalidCount,
		"createdIds":   createdIDs,
		"invalidItems": filterInvalidImportEntries(preview.Items),
	}))
}

func filterInvalidImportEntries(items []static_proxy.ImportParsedEntry) []static_proxy.ImportParsedEntry {
	var out []static_proxy.ImportParsedEntry
	for _, item := range items {
		if !item.Valid {
			out = append(out, item)
		}
	}
	if out == nil {
		return []static_proxy.ImportParsedEntry{}
	}
	return out
}

func (h *Handler) staticProxyProbe(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	id := idFromBody(r, w)
	if id <= 0 {
		return
	}
	row, err := h.repo.GetStaticProxy(id)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if row == nil {
		response.WriteJSON(w, response.ErrDefault("静态 IP 记录不存在"))
		return
	}
	box, err := h.staticProxySecretBox()
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	pass, err := box.Decrypt(row.PasswordCiphertext)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	res := static_proxy.ProbeProxy(r.Context(), static_proxy.ProbeTarget{
		ID:       row.ID,
		Protocol: row.Protocol,
		Host:     row.Host,
		Port:     row.Port,
		Username: row.Username,
		Password: pass,
		Revision: row.Revision,
	}, nil)
	var latPtr *int64
	if res.OK && res.LatencyMs > 0 {
		v := res.LatencyMs
		latPtr = &v
	}
	_, _ = h.repo.UpdateStaticProxyProbeIfRevision(row.ID, row.Revision, res.Status, res.ExitIP, latPtr, res.ErrorCode, res.CheckedAt)
	updated, _ := h.repo.GetStaticProxy(row.ID)
	counts, _ := h.repo.CountStaticProxyBindingsByProxy()
	var view *staticProxyView
	if updated != nil {
		v := toStaticProxyView(*updated, counts[updated.ID], time.Now().UnixMilli())
		view = &v
	}
	response.WriteJSON(w, response.OK(map[string]interface{}{
		"result": res,
		"item":   view,
	}))
}

func (h *Handler) staticProxyProbeBatch(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	var req struct {
		IDs []int64 `json:"ids"`
	}
	_ = decodeJSON(r.Body, &req)

	var rows []model.StaticProxy
	var err error
	ids := dedupePositiveIDs(req.IDs)
	if len(ids) > maxStaticProxyBatchProbe {
		response.WriteJSON(w, response.ErrDefault(fmt.Sprintf("单次最多探测 %d 个静态 IP", maxStaticProxyBatchProbe)))
		return
	}
	var requested int64
	if len(req.IDs) > 0 {
		requested = int64(len(ids))
		rows, err = h.repo.ListStaticProxiesByIDs(ids)
	} else {
		enabled := true
		rows, requested, err = h.repo.ListStaticProxies(repo.StaticProxyListFilter{
			Enabled:  &enabled,
			Page:     1,
			PageSize: maxStaticProxyBatchProbe,
		})
	}
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}

	box, err := h.staticProxySecretBox()
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	targets := make([]static_proxy.ProbeTarget, 0, len(rows))
	for _, row := range rows {
		pass, derr := box.Decrypt(row.PasswordCiphertext)
		if derr != nil {
			continue
		}
		targets = append(targets, static_proxy.ProbeTarget{
			ID:       row.ID,
			Protocol: row.Protocol,
			Host:     row.Host,
			Port:     row.Port,
			Username: row.Username,
			Password: pass,
			Revision: row.Revision,
		})
	}
	ctx, cancel := context.WithTimeout(r.Context(), 140*time.Second)
	defer cancel()
	results := static_proxy.ProbeBatch(ctx, targets, nil)
	onlineCount := 0
	for _, res := range results {
		if res.ErrorCode == "cancelled" {
			continue
		}
		var latPtr *int64
		if res.OK && res.LatencyMs > 0 {
			v := res.LatencyMs
			latPtr = &v
			onlineCount++
		}
		_, _ = h.repo.UpdateStaticProxyProbeIfRevision(res.ProxyID, res.Revision, res.Status, res.ExitIP, latPtr, res.ErrorCode, res.CheckedAt)
	}
	response.WriteJSON(w, response.OK(map[string]interface{}{
		"totalCount":   len(results),
		"omittedCount": requested - int64(len(results)),
		"onlineCount":  onlineCount,
		"offlineCount": len(results) - onlineCount,
		"results":      results,
	}))
}

func equalInt64Ptr(a, b *int64) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return *a == *b
}
