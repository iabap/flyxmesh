package handler

import (
	"fmt"
	"net/http"
	"strings"
	"time"

	"go-backend/internal/http/response"
	"go-backend/internal/kernel"
	"go-backend/internal/static_proxy"
	"go-backend/internal/store/model"
)

type staticProxyBindingView struct {
	ID                    int64    `json:"id"`
	Name                  string   `json:"name"`
	StaticProxyID         int64    `json:"staticProxyId"`
	StaticProxyName       string   `json:"staticProxyName"`
	StaticProxyProtocol   string   `json:"staticProxyProtocol"`
	StaticProxyHost       string   `json:"staticProxyHost"`
	StaticProxyPort       int      `json:"staticProxyPort"`
	StaticProxyExitIP     string   `json:"staticProxyExitIp"`
	StaticProxyStatus     string   `json:"staticProxyStatus"`
	StaticProxyLatencyMs  *int64   `json:"staticProxyLatencyMs"`
	StaticProxyRegion     string   `json:"staticProxyRegion"`
	StaticProxyUDPEnabled bool     `json:"staticProxyUdpEnabled"`
	StaticProxyActive     bool     `json:"staticProxyActive"`
	SourceType            string   `json:"sourceType"`
	SourceID              int64    `json:"sourceId"`
	SourceRelayID         *int64   `json:"sourceRelayId"`
	SourceLabel           string   `json:"sourceLabel"`
	EntryEndpoints        []string `json:"entryEndpoints"`
	TargetNodeID          int64    `json:"targetNodeId"`
	TargetNodeName        string   `json:"targetNodeName"`
	TargetKernelID        int64    `json:"targetKernelId"`
	TargetKernelType      string   `json:"targetKernelType"`
	TargetInboundID       int64    `json:"targetInboundId"`
	TargetInboundName     string   `json:"targetInboundName"`
	TargetInboundProtocol string   `json:"targetInboundProtocol"`
	RouteUser             string   `json:"routeUser"`
	HasExportToken        bool     `json:"hasExportToken"`
	GroupIDs              []int64  `json:"groupIds"`
	CompatibleFormats     []string `json:"compatibleFormats"`
	IncompatibleReason    string   `json:"incompatibleReason,omitempty"`
	SyncStatus            string   `json:"syncStatus"`
	SyncError             string   `json:"syncError,omitempty"`
	DesiredRevision       int64    `json:"desiredRevision"`
	AppliedRevision       int64    `json:"appliedRevision"`
	ChainSummary          string   `json:"chainSummary"`
	Enabled               bool     `json:"enabled"`
	SortOrder             int      `json:"sortOrder"`
	CreatedAt             int64    `json:"createdAt"`
	UpdatedAt             int64    `json:"updatedAt"`
}

func (h *Handler) buildBindingViews(bindings []model.StaticProxyBinding) ([]staticProxyBindingView, error) {
	proxies, err := h.repo.ListAllStaticProxies()
	if err != nil {
		return nil, err
	}
	proxyMap := make(map[int64]model.StaticProxy, len(proxies))
	for _, p := range proxies {
		proxyMap[p.ID] = p
	}
	nodes, _ := h.repo.ListAllNodes()
	nodeMap := make(map[int64]model.Node, len(nodes))
	for _, n := range nodes {
		nodeMap[n.ID] = n
	}
	kernels, _ := h.repo.ListNodeKernels(0)
	kernelMap := make(map[int64]model.NodeKernel, len(kernels))
	for _, k := range kernels {
		kernelMap[k.ID] = k
	}
	inbounds, _ := h.repo.ListNodeInbounds()
	inboundMap := make(map[int64]model.NodeInbound, len(inbounds))
	for _, in := range inbounds {
		inboundMap[in.ID] = in
	}
	relays, _ := h.relayViews(0)
	relayMap := make(map[int64]relayView, len(relays))
	for _, rel := range relays {
		relayMap[rel.ID] = rel
	}
	links, _ := h.repo.ListAllStaticProxyBindingGroups()
	groupsByBinding := make(map[int64][]int64)
	for _, l := range links {
		groupsByBinding[l.BindingID] = append(groupsByBinding[l.BindingID], l.NodeGroupID)
	}
	syncs, _ := h.repo.ListStaticProxyKernelSyncs()
	syncMap := make(map[int64]model.StaticProxyKernelSync, len(syncs))
	for _, s := range syncs {
		syncMap[s.KernelID] = s
	}

	nowMs := time.Now().UnixMilli()
	out := make([]staticProxyBindingView, 0, len(bindings))
	for _, b := range bindings {
		p := proxyMap[b.StaticProxyID]
		n := nodeMap[b.TargetNodeID]
		k := kernelMap[b.TargetKernelID]
		inRow := inboundMap[b.TargetInboundID]

		groupIDs := groupsByBinding[b.ID]
		if groupIDs == nil {
			groupIDs = []int64{}
		}

		sourceLabel := ""
		var entryEndpoints []string
		if b.SourceType == model.StaticProxySourceNode {
			sourceLabel = fmt.Sprintf("%s (%s)", firstNonEmpty(n.Name, fmt.Sprintf("节点#%d", b.TargetNodeID)), firstNonEmpty(inRow.Name, fmt.Sprintf("入站#%d", b.TargetInboundID)))
			if host := inboundShareAddress(&inRow, &n); host != "" {
				entryEndpoints = []string{fmt.Sprintf("%s:%d", host, effectiveSharePort(&inRow))}
			}
		} else if b.SourceRelayID != nil {
			if rel, ok := relayMap[*b.SourceRelayID]; ok {
				sourceLabel = firstNonEmpty(rel.Name, rel.TunnelName)
				for _, e := range rel.Entries {
					host := e.Host
					if rel.ShareHost != "" {
						host = rel.ShareHost
					}
					entryEndpoints = append(entryEndpoints, fmt.Sprintf("%s:%d", host, e.Port))
				}
			} else {
				sourceLabel = fmt.Sprintf("隧道#%d (线路已删除)", b.SourceID)
			}
		}
		if entryEndpoints == nil {
			entryEndpoints = []string{}
		}

		syncStatus := model.StaticProxySyncApplied
		var syncErr string
		var desiredRev, appliedRev int64
		if s, ok := syncMap[b.TargetKernelID]; ok {
			syncStatus = s.Status
			syncErr = staticProxyDiagnosticMessage(s.ErrorMessage)
			desiredRev = s.DesiredRevision
			appliedRev = s.AppliedRevision
		}

		formats, incompat := bindingFormatCompatibility(&inRow, k, entryEndpoints)
		proxyDisplay := p.Name
		if p.ExitIP != "" {
			proxyDisplay = fmt.Sprintf("%s (%s)", p.Name, p.ExitIP)
		} else if p.Host != "" {
			proxyDisplay = fmt.Sprintf("%s (%s:%d)", p.Name, p.Host, p.Port)
		}
		landingDisplay := fmt.Sprintf("%s/%s", firstNonEmpty(n.Name, fmt.Sprintf("节点#%d", b.TargetNodeID)), firstNonEmpty(inRow.Name, fmt.Sprintf("入站#%d", b.TargetInboundID)))
		chainSummary := fmt.Sprintf("%s → %s", landingDisplay, proxyDisplay)
		if b.SourceType == model.StaticProxySourceTunnel {
			chainSummary = fmt.Sprintf("%s → %s → %s", firstNonEmpty(sourceLabel, fmt.Sprintf("隧道#%d", b.SourceID)), landingDisplay, proxyDisplay)
		}

		out = append(out, staticProxyBindingView{
			ID:                    b.ID,
			Name:                  b.Name,
			StaticProxyID:         b.StaticProxyID,
			StaticProxyName:       p.Name,
			StaticProxyProtocol:   p.Protocol,
			StaticProxyHost:       p.Host,
			StaticProxyPort:       p.Port,
			StaticProxyExitIP:     p.ExitIP,
			StaticProxyStatus:     p.Status,
			StaticProxyLatencyMs:  p.LatencyMs,
			StaticProxyRegion:     p.Region,
			StaticProxyUDPEnabled: p.UDPEnabled,
			StaticProxyActive:     static_proxy.IsProxyActive(&p, nowMs),
			SourceType:            b.SourceType,
			SourceID:              b.SourceID,
			SourceRelayID:         b.SourceRelayID,
			SourceLabel:           sourceLabel,
			EntryEndpoints:        entryEndpoints,
			TargetNodeID:          b.TargetNodeID,
			TargetNodeName:        n.Name,
			TargetKernelID:        b.TargetKernelID,
			TargetKernelType:      k.KernelType,
			TargetInboundID:       b.TargetInboundID,
			TargetInboundName:     inRow.Name,
			TargetInboundProtocol: inRow.Protocol,
			RouteUser:             b.RouteUser,
			HasExportToken:        b.ExportTokenHash != nil && *b.ExportTokenHash != "",
			GroupIDs:              groupIDs,
			CompatibleFormats:     formats,
			IncompatibleReason:    incompat,
			SyncStatus:            syncStatus,
			SyncError:             syncErr,
			DesiredRevision:       desiredRev,
			AppliedRevision:       appliedRev,
			ChainSummary:          chainSummary,
			Enabled:               b.Enabled,
			SortOrder:             b.SortOrder,
			CreatedAt:             b.CreatedAt,
			UpdatedAt:             b.UpdatedAt,
		})
	}
	return out, nil
}

func bindingFormatCompatibility(row *model.NodeInbound, k model.NodeKernel, entries []string) ([]string, string) {
	if row == nil || row.ID == 0 {
		return []string{}, "落地入站不存在"
	}
	if err := static_proxy.ValidateTargetCompatibility(k, *row); err != nil {
		return []string{}, err.Error()
	}
	if len(entries) == 0 {
		return []string{}, "暂无可用入口地址"
	}
	in, err := inboundFromModel(*row)
	if err != nil {
		return []string{}, err.Error()
	}
	ep := kernel.Endpoint{Name: row.Name, Host: "example.com", Port: 443, Inbound: in}
	var formats []string
	if _, ok := kernel.ShareURI(ep); ok {
		formats = append(formats, kernel.FormatBase64)
	}
	if _, ok := kernel.ClashProxy(ep); ok {
		formats = append(formats, kernel.FormatClash)
	}
	if _, ok := kernel.SingboxOutbounds(ep); ok {
		formats = append(formats, kernel.FormatSingbox)
	}
	if _, ok := kernel.SurgeLine(ep); ok {
		formats = append(formats, kernel.FormatSurge)
	}
	if formats == nil {
		formats = []string{}
	}
	return formats, ""
}

func (h *Handler) staticProxyBindingList(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	rows, err := h.repo.ListStaticProxyBindings()
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	views, err := h.buildBindingViews(rows)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	response.WriteJSON(w, response.OK(map[string]interface{}{
		"items": views,
	}))
}

func (h *Handler) staticProxyBindingGet(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	id := idFromBody(r, w)
	if id <= 0 {
		return
	}
	row, err := h.repo.GetStaticProxyBinding(id)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if row == nil {
		response.WriteJSON(w, response.ErrDefault("组合绑定不存在"))
		return
	}
	views, err := h.buildBindingViews([]model.StaticProxyBinding{*row})
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	response.WriteJSON(w, response.OK(views[0]))
}

type staticProxyBindingRequest struct {
	ID            int64   `json:"id"`
	Name          string  `json:"name"`
	StaticProxyID int64   `json:"staticProxyId"`
	SourceType    string  `json:"sourceType"`
	SourceID      int64   `json:"sourceId"`
	SourceRelayID *int64  `json:"sourceRelayId"`
	GroupIDs      []int64 `json:"groupIds"`
	Enabled       *bool   `json:"enabled"`
	SortOrder     int     `json:"sortOrder"`
}

func (h *Handler) staticProxyBindingCreate(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	var req staticProxyBindingRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		response.WriteJSON(w, response.ErrDefault("请求参数错误"))
		return
	}
	proxy, err := h.repo.GetStaticProxy(req.StaticProxyID)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if proxy == nil {
		response.WriteJSON(w, response.ErrDefault("静态 IP 不存在"))
		return
	}
	target, err := h.resolveBindingTarget(req.SourceType, req.SourceID, req.SourceRelayID)
	if err != nil {
		response.WriteJSON(w, response.ErrDefault(err.Error()))
		return
	}
	name := strings.TrimSpace(req.Name)
	if name == "" {
		name = fmt.Sprintf("%s → Static-Proxy-%d", target.DefaultName, proxy.ID)
	}
	if len([]rune(name)) > 100 {
		name = string([]rune(name)[:100])
	}
	box, err := h.staticProxySecretBox()
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	credCipher, err := box.Encrypt(kernel.RandomPassword())
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	enabled := true
	if req.Enabled != nil {
		enabled = *req.Enabled
	}
	now := time.Now().UnixMilli()
	b := &model.StaticProxyBinding{
		Name:                 name,
		StaticProxyID:        proxy.ID,
		SourceType:           target.SourceType,
		SourceID:             target.SourceID,
		SourceRelayID:        target.SourceRelayID,
		TargetNodeID:         target.TargetNodeID,
		TargetKernelID:       target.TargetKernelID,
		TargetInboundID:      target.TargetInboundID,
		CredentialID:         kernel.NewUUID(),
		CredentialCiphertext: credCipher,
		Enabled:              enabled,
		SortOrder:            req.SortOrder,
		CreatedAt:            now,
		UpdatedAt:            now,
	}
	if err := h.repo.CreateStaticProxyBindingTx(b, dedupePositiveIDs(req.GroupIDs), now); err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	warnings := h.syncStaticProxyKernels([]int64{b.TargetKernelID})
	views, _ := h.buildBindingViews([]model.StaticProxyBinding{*b})
	var data interface{}
	if len(views) > 0 {
		data = views[0]
	}
	if len(warnings) > 0 {
		response.WriteJSON(w, response.R{
			Code: 0,
			Msg:  "已创建，但下发到服务器失败：" + strings.Join(warnings, "；"),
			Data: data,
			TS:   now,
		})
		return
	}
	response.WriteJSON(w, response.OK(data))
}

func (h *Handler) staticProxyBindingUpdate(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	var req staticProxyBindingRequest
	if err := decodeJSON(r.Body, &req); err != nil || req.ID <= 0 {
		response.WriteJSON(w, response.ErrDefault("请求参数错误"))
		return
	}
	existing, err := h.repo.GetStaticProxyBinding(req.ID)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if existing == nil {
		response.WriteJSON(w, response.ErrDefault("组合绑定不存在"))
		return
	}
	proxyID := existing.StaticProxyID
	if req.StaticProxyID > 0 {
		proxyID = req.StaticProxyID
	}
	proxy, err := h.repo.GetStaticProxy(proxyID)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if proxy == nil {
		response.WriteJSON(w, response.ErrDefault("静态 IP 不存在"))
		return
	}

	sourceType := existing.SourceType
	sourceID := existing.SourceID
	sourceRelayID := existing.SourceRelayID
	if strings.TrimSpace(req.SourceType) != "" {
		sourceType = req.SourceType
	}
	if req.SourceID > 0 {
		sourceID = req.SourceID
		sourceRelayID = req.SourceRelayID
	}
	target, err := h.resolveBindingTarget(sourceType, sourceID, sourceRelayID)
	if err != nil {
		response.WriteJSON(w, response.ErrDefault(err.Error()))
		return
	}
	name := strings.TrimSpace(req.Name)
	if name == "" {
		name = existing.Name
	}
	if len([]rune(name)) > 100 {
		response.WriteJSON(w, response.ErrDefault("名称不能超过 100 个字"))
		return
	}
	enabled := existing.Enabled
	if req.Enabled != nil {
		enabled = *req.Enabled
	}

	oldKernelID := existing.TargetKernelID
	oldNodeID := existing.TargetNodeID
	now := time.Now().UnixMilli()

	proxyChanged := existing.StaticProxyID != proxy.ID
	existing.Name = name
	existing.StaticProxyID = proxy.ID
	existing.SourceType = target.SourceType
	existing.SourceID = target.SourceID
	existing.SourceRelayID = target.SourceRelayID
	existing.TargetNodeID = target.TargetNodeID
	existing.TargetKernelID = target.TargetKernelID
	existing.TargetInboundID = target.TargetInboundID
	existing.Enabled = enabled
	existing.SortOrder = req.SortOrder
	existing.UpdatedAt = now

	affectedKernels := []int64{existing.TargetKernelID}
	nodeByKernel := map[int64]int64{existing.TargetKernelID: existing.TargetNodeID}
	if oldKernelID > 0 && oldKernelID != existing.TargetKernelID {
		affectedKernels = append(affectedKernels, oldKernelID)
		nodeByKernel[oldKernelID] = oldNodeID
	}
	if err := h.repo.UpdateStaticProxyBindingTx(existing, proxyChanged, req.GroupIDs, nodeByKernel, now); err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	warnings := h.syncStaticProxyKernels(affectedKernels)
	views, _ := h.buildBindingViews([]model.StaticProxyBinding{*existing})
	var data interface{}
	if len(views) > 0 {
		data = views[0]
	}
	if len(warnings) > 0 {
		response.WriteJSON(w, response.R{
			Code: 0,
			Msg:  "已更新，但下发到服务器失败：" + strings.Join(warnings, "；"),
			Data: data,
			TS:   now,
		})
		return
	}
	response.WriteJSON(w, response.OK(data))
}

func (h *Handler) staticProxyBindingDelete(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	id := idFromBody(r, w)
	if id <= 0 {
		return
	}
	existing, err := h.repo.GetStaticProxyBinding(id)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if existing == nil {
		response.WriteJSON(w, response.ErrDefault("组合绑定不存在"))
		return
	}
	now := time.Now().UnixMilli()
	if err := h.repo.DeleteStaticProxyBindingTx(existing, now); err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	warnings := h.syncStaticProxyKernels([]int64{existing.TargetKernelID})
	if len(warnings) > 0 {
		response.WriteJSON(w, response.R{
			Code: 0,
			Msg:  "已删除，但服务器配置清理失败：" + strings.Join(warnings, "；"),
			TS:   now,
		})
		return
	}
	response.WriteJSON(w, response.OKEmpty())
}

func (h *Handler) staticProxyBindingToggle(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	var req struct {
		ID      int64 `json:"id"`
		Enabled bool  `json:"enabled"`
	}
	if err := decodeJSON(r.Body, &req); err != nil || req.ID <= 0 {
		response.WriteJSON(w, response.ErrDefault("请求参数错误"))
		return
	}
	existing, err := h.repo.GetStaticProxyBinding(req.ID)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if existing == nil {
		response.WriteJSON(w, response.ErrDefault("组合绑定不存在"))
		return
	}
	now := time.Now().UnixMilli()
	existing.Enabled = req.Enabled
	existing.UpdatedAt = now
	if err := h.repo.SetStaticProxyBindingEnabled(existing, req.Enabled, now); err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	warnings := h.syncStaticProxyKernels([]int64{existing.TargetKernelID})
	views, _ := h.buildBindingViews([]model.StaticProxyBinding{*existing})
	var data interface{}
	if len(views) > 0 {
		data = views[0]
	}
	if len(warnings) > 0 {
		response.WriteJSON(w, response.R{
			Code: 0,
			Msg:  "已保存，但下发到服务器失败：" + strings.Join(warnings, "；"),
			Data: data,
			TS:   now,
		})
		return
	}
	response.WriteJSON(w, response.OK(data))
}

func (h *Handler) staticProxyBindingBatchCreate(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	var req struct {
		Sources []struct {
			SourceType    string `json:"sourceType"`
			SourceID      int64  `json:"sourceId"`
			SourceRelayID *int64 `json:"sourceRelayId"`
		} `json:"sources"`
		StaticProxyIDs []int64 `json:"staticProxyIds"`
		NamePrefix     string  `json:"namePrefix"`
		GroupIDs       []int64 `json:"groupIds"`
		Enabled        *bool   `json:"enabled"`
	}
	if err := decodeJSON(r.Body, &req); err != nil {
		response.WriteJSON(w, response.ErrDefault("请求参数错误"))
		return
	}
	if len(req.Sources) == 0 || len(req.StaticProxyIDs) == 0 {
		response.WriteJSON(w, response.ErrDefault("请至少选择一个前置线路和一个静态 IP"))
		return
	}
	if len(req.Sources)*len(req.StaticProxyIDs) > 200 {
		response.WriteJSON(w, response.ErrDefault("单次最多批量生成 200 条组合"))
		return
	}

	proxies, err := h.repo.ListStaticProxiesByIDs(dedupePositiveIDs(req.StaticProxyIDs))
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	proxyMap := make(map[int64]model.StaticProxy, len(proxies))
	for _, p := range proxies {
		proxyMap[p.ID] = p
	}
	existingBindings, err := h.repo.ListStaticProxyBindings()
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	dupSet := make(map[string]bool, len(existingBindings))
	for _, b := range existingBindings {
		var rid int64
		if b.SourceRelayID != nil {
			rid = *b.SourceRelayID
		}
		dupSet[fmt.Sprintf("%d|%s|%d|%d", b.StaticProxyID, b.SourceType, b.SourceID, rid)] = true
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
	groupIDs := dedupePositiveIDs(req.GroupIDs)
	now := time.Now().UnixMilli()
	prefix := strings.TrimSpace(req.NamePrefix)

	var createdIDs []int64
	var skipped []string
	var kernelIDs []int64
	seenKernel := make(map[int64]bool)

	for _, src := range req.Sources {
		target, terr := h.resolveBindingTarget(src.SourceType, src.SourceID, src.SourceRelayID)
		if terr != nil {
			skipped = append(skipped, fmt.Sprintf("线路(%s:%d): %s", src.SourceType, src.SourceID, terr.Error()))
			continue
		}
		var rid int64
		if target.SourceRelayID != nil {
			rid = *target.SourceRelayID
		}
		for _, pid := range dedupePositiveIDs(req.StaticProxyIDs) {
			p, ok := proxyMap[pid]
			if !ok {
				skipped = append(skipped, fmt.Sprintf("静态IP#%d: 不存在", pid))
				continue
			}
			dupKey := fmt.Sprintf("%d|%s|%d|%d", pid, target.SourceType, target.SourceID, rid)
			if dupSet[dupKey] {
				skipped = append(skipped, fmt.Sprintf("%s → %s: 已存在相同组合", target.DefaultName, p.Name))
				continue
			}
			credCipher, cerr := box.Encrypt(kernel.RandomPassword())
			if cerr != nil {
				skipped = append(skipped, cerr.Error())
				continue
			}
			name := fmt.Sprintf("%s → Static-Proxy-%d", target.DefaultName, p.ID)
			if prefix != "" {
				name = prefix + name
			}
			if len([]rune(name)) > 100 {
				name = string([]rune(name)[:100])
			}
			b := &model.StaticProxyBinding{
				Name:                 name,
				StaticProxyID:        pid,
				SourceType:           target.SourceType,
				SourceID:             target.SourceID,
				SourceRelayID:        target.SourceRelayID,
				TargetNodeID:         target.TargetNodeID,
				TargetKernelID:       target.TargetKernelID,
				TargetInboundID:      target.TargetInboundID,
				CredentialID:         kernel.NewUUID(),
				CredentialCiphertext: credCipher,
				Enabled:              enabled,
				CreatedAt:            now,
				UpdatedAt:            now,
			}
			if err := h.repo.CreateStaticProxyBindingTx(b, groupIDs, now); err != nil {
				skipped = append(skipped, err.Error())
				continue
			}
			dupSet[dupKey] = true
			createdIDs = append(createdIDs, b.ID)
			if !seenKernel[b.TargetKernelID] {
				seenKernel[b.TargetKernelID] = true
				kernelIDs = append(kernelIDs, b.TargetKernelID)
			}
		}
	}

	warnings := h.syncStaticProxyKernels(kernelIDs)
	if createdIDs == nil {
		createdIDs = []int64{}
	}
	if skipped == nil {
		skipped = []string{}
	}
	if warnings == nil {
		warnings = []string{}
	}
	response.WriteJSON(w, response.OK(map[string]interface{}{
		"createdCount": len(createdIDs),
		"createdIds":   createdIDs,
		"skipped":      skipped,
		"warnings":     warnings,
	}))
}

func (h *Handler) staticProxyBindingRebind(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	var req struct {
		ID            int64 `json:"id"`
		StaticProxyID int64 `json:"staticProxyId"`
	}
	if err := decodeJSON(r.Body, &req); err != nil || req.ID <= 0 || req.StaticProxyID <= 0 {
		response.WriteJSON(w, response.ErrDefault("请求参数错误"))
		return
	}
	existing, err := h.repo.GetStaticProxyBinding(req.ID)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if existing == nil {
		response.WriteJSON(w, response.ErrDefault("组合绑定不存在"))
		return
	}
	proxy, err := h.repo.GetStaticProxy(req.StaticProxyID)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if proxy == nil {
		response.WriteJSON(w, response.ErrDefault("目标静态 IP 不存在"))
		return
	}
	now := time.Now().UnixMilli()
	if err := h.repo.RebindStaticProxyBindingTx(existing, proxy.ID, now); err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	warnings := h.syncStaticProxyKernels([]int64{existing.TargetKernelID})
	updated, _ := h.repo.GetStaticProxyBinding(existing.ID)
	var data interface{}
	if updated != nil {
		if views, _ := h.buildBindingViews([]model.StaticProxyBinding{*updated}); len(views) > 0 {
			data = views[0]
		}
	}
	if len(warnings) > 0 {
		response.WriteJSON(w, response.R{
			Code: 0,
			Msg:  "已热换绑，但下发到服务器失败：" + strings.Join(warnings, "；"),
			Data: data,
			TS:   now,
		})
		return
	}
	response.WriteJSON(w, response.OK(data))
}

func (h *Handler) staticProxyBindingGroups(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	var req struct {
		BindingID int64   `json:"bindingId"`
		GroupIDs  []int64 `json:"groupIds"`
	}
	if err := decodeJSON(r.Body, &req); err != nil || req.BindingID <= 0 {
		response.WriteJSON(w, response.ErrDefault("请求参数错误"))
		return
	}
	existing, err := h.repo.GetStaticProxyBinding(req.BindingID)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if existing == nil {
		response.WriteJSON(w, response.ErrDefault("组合绑定不存在"))
		return
	}
	groups, err := h.repo.ListNodeGroups()
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	validGroup := make(map[int64]bool, len(groups))
	for _, g := range groups {
		validGroup[g.ID] = true
	}
	var filtered []int64
	for _, gid := range dedupePositiveIDs(req.GroupIDs) {
		if validGroup[gid] {
			filtered = append(filtered, gid)
		}
	}
	now := time.Now().UnixMilli()
	if err := h.repo.SetStaticProxyBindingGroupsTx(existing, filtered, now); err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	warnings := h.syncStaticProxyKernels([]int64{existing.TargetKernelID})
	views, _ := h.buildBindingViews([]model.StaticProxyBinding{*existing})
	var data interface{}
	if len(views) > 0 {
		data = views[0]
	}
	if len(warnings) > 0 {
		response.WriteJSON(w, response.R{
			Code: 0,
			Msg:  "订阅分组已保存，但下发到服务器失败：" + strings.Join(warnings, "；"),
			Data: data,
			TS:   now,
		})
		return
	}
	response.WriteJSON(w, response.OK(data))
}

func (h *Handler) staticProxyBindingShare(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	id := idFromBody(r, w)
	if id <= 0 {
		return
	}
	b, err := h.repo.GetStaticProxyBinding(id)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if b == nil {
		response.WriteJSON(w, response.ErrDefault("组合绑定不存在"))
		return
	}
	box, err := h.staticProxySecretBox()
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	credPass, err := box.Decrypt(b.CredentialCiphertext)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	cred := kernel.StaticProxyCredential{
		UUID:      b.CredentialID,
		Password:  credPass,
		RouteUser: b.RouteUser,
	}
	endpoints, reason := h.staticProxyEndpointsForBinding(b, cred)
	if reason != "" {
		response.WriteJSON(w, response.ErrDefault(reason))
		return
	}
	entries := make([]shareEntry, 0, len(endpoints))
	for _, ep := range endpoints {
		kind := "relay"
		if ep.Direct {
			kind = "direct"
		}
		uri, _ := kernel.ShareURI(ep)
		surge, _ := kernel.SurgeLine(ep)
		entries = append(entries, shareEntry{
			Name:  ep.Name,
			Kind:  kind,
			Host:  ep.Host,
			Port:  ep.Port,
			URI:   uri,
			Surge: surge,
		})
	}
	response.WriteJSON(w, response.OK(map[string]interface{}{
		"entries": entries,
	}))
}

func (h *Handler) staticProxyBindingExportToken(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	var req struct {
		ID     int64 `json:"id"`
		Revoke bool  `json:"revoke"`
	}
	if err := decodeJSON(r.Body, &req); err != nil || req.ID <= 0 {
		response.WriteJSON(w, response.ErrDefault("请求参数错误"))
		return
	}
	existing, err := h.repo.GetStaticProxyBinding(req.ID)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if existing == nil {
		response.WriteJSON(w, response.ErrDefault("组合绑定不存在"))
		return
	}
	now := time.Now().UnixMilli()
	if req.Revoke {
		existing.ExportTokenHash = nil
		existing.UpdatedAt = now
		if err := h.repo.SetStaticProxyBindingToken(existing, existing.ExportTokenHash, now); err != nil {
			response.WriteJSON(w, response.Err(-2, err.Error()))
			return
		}
		response.WriteJSON(w, response.OK(map[string]interface{}{
			"hasExportToken": false,
		}))
		return
	}
	token, err := static_proxy.NewExportToken()
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	hash := static_proxy.HashExportToken(token)
	existing.ExportTokenHash = &hash
	existing.UpdatedAt = now
	if err := h.repo.SetStaticProxyBindingToken(existing, existing.ExportTokenHash, now); err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	response.WriteJSON(w, response.OK(map[string]interface{}{
		"hasExportToken": true,
		"token":          token,
		"path":           "/api/v1/open_api/static-proxy-sub/" + token,
	}))
}

func (h *Handler) staticProxyBindingProbe(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	id := idFromBody(r, w)
	if id <= 0 {
		return
	}
	b, err := h.repo.GetStaticProxyBinding(id)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if b == nil {
		response.WriteJSON(w, response.ErrDefault("组合绑定不存在"))
		return
	}
	proxy, err := h.repo.GetStaticProxy(b.StaticProxyID)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	if proxy == nil {
		response.WriteJSON(w, response.ErrDefault("关联的静态 IP 不存在"))
		return
	}
	box, err := h.staticProxySecretBox()
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	proxyPass, err := box.Decrypt(proxy.PasswordCiphertext)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	credPass, err := box.Decrypt(b.CredentialCiphertext)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}

	k, _ := h.repo.GetNodeKernel(b.TargetKernelID)
	syncRec, _ := h.repo.GetStaticProxyKernelSync(b.TargetKernelID)
	kernelSynced := k != nil && k.AppliedHash != "" && k.AppliedHash == k.ConfigHash
	if syncRec != nil && (syncRec.Status != model.StaticProxySyncApplied || syncRec.AppliedRevision < syncRec.DesiredRevision) {
		kernelSynced = false
	}

	cred := kernel.StaticProxyCredential{UUID: b.CredentialID, Password: credPass, RouteUser: b.RouteUser}
	endpoints, endpointErr := h.staticProxyEndpointsForBinding(b, cred)

	entryReachable := false
	var entryLatencyMs int64
	var entryError string
	if endpointErr != "" {
		entryError = endpointErr
	} else if len(endpoints) > 0 {
		ep := endpoints[0]
		probe, perr := probePublicStaticProxyEntry(r.Context(), ep.Host, ep.Port)
		if perr != nil {
			entryError = perr.Error()
		} else {
			entryReachable = probe.OK
			entryLatencyMs = probe.LatencyMs
			entryError = probe.Error
		}
	}

	// If the landing inbound itself speaks SOCKS5 or HTTP, perform a full
	// end-to-end probe through the published entry -> landing kernel -> upstream.
	if endpointErr == "" && len(endpoints) > 0 && (endpoints[0].Inbound.Protocol == kernel.ProtocolSOCKS || endpoints[0].Inbound.Protocol == kernel.ProtocolHTTP) {
		proto := model.StaticProxyProtocolHTTP
		if endpoints[0].Inbound.Protocol == kernel.ProtocolSOCKS {
			proto = model.StaticProxyProtocolSOCKS5
		}
		e2e := static_proxy.ProbeProxy(r.Context(), static_proxy.ProbeTarget{
			ID:       proxy.ID,
			Protocol: proto,
			Host:     endpoints[0].Host,
			Port:     endpoints[0].Port,
			Username: b.RouteUser,
			Password: credPass,
			Revision: proxy.Revision,
		}, nil)
		response.WriteJSON(w, response.OK(map[string]interface{}{
			"ok":             e2e.OK && kernelSynced,
			"mode":           "end_to_end",
			"kernelSynced":   kernelSynced,
			"entryReachable": entryReachable,
			"entryLatencyMs": entryLatencyMs,
			"upstreamOk":     e2e.OK,
			"exitIp":         e2e.ExitIP,
			"latencyMs":      e2e.LatencyMs,
			"errorCode":      e2e.ErrorCode,
			"error":          e2e.Error,
			"checkedAt":      e2e.CheckedAt,
		}))
		return
	}

	upstream := static_proxy.ProbeProxy(r.Context(), static_proxy.ProbeTarget{
		ID:       proxy.ID,
		Protocol: proxy.Protocol,
		Host:     proxy.Host,
		Port:     proxy.Port,
		Username: proxy.Username,
		Password: proxyPass,
		Revision: proxy.Revision,
	}, nil)
	var latPtr *int64
	if upstream.OK && upstream.LatencyMs > 0 {
		v := upstream.LatencyMs
		latPtr = &v
	}
	_, _ = h.repo.UpdateStaticProxyProbeIfRevision(proxy.ID, proxy.Revision, upstream.Status, upstream.ExitIP, latPtr, upstream.ErrorCode, upstream.CheckedAt)

	ok := kernelSynced && entryReachable && upstream.OK
	errMsg := firstNonEmpty(entryError, upstream.Error)
	if !kernelSynced && errMsg == "" {
		errMsg = "落地节点配置尚未同步生效"
	}
	response.WriteJSON(w, response.OK(map[string]interface{}{
		"ok":             ok,
		"mode":           "split_check",
		"kernelSynced":   kernelSynced,
		"entryReachable": entryReachable,
		"entryLatencyMs": entryLatencyMs,
		"upstreamOk":     upstream.OK,
		"exitIp":         upstream.ExitIP,
		"latencyMs":      upstream.LatencyMs,
		"errorCode":      upstream.ErrorCode,
		"error":          errMsg,
		"checkedAt":      upstream.CheckedAt,
	}))
}

func (h *Handler) staticProxyBindingRetry(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	var req struct {
		KernelID int64 `json:"kernelId"`
	}
	_ = decodeJSON(r.Body, &req)
	var kernelIDs []int64
	if req.KernelID > 0 {
		kernelIDs = []int64{req.KernelID}
	} else {
		syncs, err := h.repo.ListStaticProxyKernelSyncs()
		if err != nil {
			response.WriteJSON(w, response.Err(-2, err.Error()))
			return
		}
		for _, s := range syncs {
			if s.Status != model.StaticProxySyncApplied || s.AppliedRevision < s.DesiredRevision {
				kernelIDs = append(kernelIDs, s.KernelID)
			}
		}
	}
	warnings := h.syncStaticProxyKernels(kernelIDs)
	if len(warnings) > 0 {
		response.WriteJSON(w, response.R{
			Code: 0,
			Msg:  "重试完成，但部分节点仍失败：" + strings.Join(warnings, "；"),
			Data: map[string]interface{}{"retriedCount": len(kernelIDs), "warnings": warnings},
			TS:   time.Now().UnixMilli(),
		})
		return
	}
	response.WriteJSON(w, response.OK(map[string]interface{}{
		"retriedCount": len(kernelIDs),
		"warnings":     []string{},
	}))
}
