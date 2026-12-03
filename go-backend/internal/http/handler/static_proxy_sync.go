package handler

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"sort"
	"strings"
	"time"

	"go-backend/internal/kernel"
	"go-backend/internal/static_proxy"
	"go-backend/internal/store/model"
	"go-backend/internal/store/repo"
)

const staticProxySyncLoopInterval = 30 * time.Second

func (h *Handler) staticProxySecretBox() (*static_proxy.SecretBox, error) {
	if h == nil {
		return nil, fmt.Errorf("handler not initialized")
	}
	return static_proxy.NewSecretBox(h.jwtSecret)
}

func (h *Handler) buildKernelStaticProxyBindings(k *model.NodeKernel, now time.Time, snapshot *staticProxyApplySnapshot) ([]kernel.StaticProxyKernelBinding, error) {
	if h == nil || h.repo == nil || k.ID <= 0 {
		return nil, nil
	}
	bindings, err := h.repo.ListStaticProxyBindingsByKernel(k.ID)
	if err != nil {
		return nil, err
	}
	if len(bindings) == 0 {
		return nil, nil
	}
	if k.KernelType != kernel.TypeXray && k.KernelType != kernel.TypeSingbox {
		return nil, nil
	}
	inbounds, err := h.repo.ListNodeInboundsByKernel(k.ID)
	if err != nil {
		return nil, err
	}
	inboundMap := make(map[int64]model.NodeInbound, len(inbounds))
	for _, row := range inbounds {
		inboundMap[row.ID] = row
	}

	proxies, err := h.repo.ListAllStaticProxies()
	if err != nil {
		return nil, err
	}
	proxyMap := make(map[int64]model.StaticProxy, len(proxies))
	for _, p := range proxies {
		proxyMap[p.ID] = p
	}

	box, err := h.staticProxySecretBox()
	if err != nil {
		return nil, err
	}

	links, err := h.repo.ListAllStaticProxyBindingGroups()
	if err != nil {
		return nil, err
	}
	groupsByBinding := make(map[int64][]int64)
	for _, l := range links {
		groupsByBinding[l.BindingID] = append(groupsByBinding[l.BindingID], l.NodeGroupID)
	}

	subs, err := h.repo.ListSubscriptions()
	if err != nil {
		return nil, err
	}
	subsByGroup := make(map[int64][]model.Subscription)
	for _, sub := range subs {
		if ok, _ := static_proxy.SubscriptionEligibleForStaticProxy(&sub, now); !ok {
			continue
		}
		for _, gid := range repo.ParseGroupIDs(sub.GroupIDs) {
			subsByGroup[gid] = append(subsByGroup[gid], sub)
		}
	}

	relays, _ := h.relayViews(0)
	relayMap := make(map[int64]relayView, len(relays))
	for _, rel := range relays {
		relayMap[rel.ID] = rel
	}

	nowMs := now.UnixMilli()
	var out []kernel.StaticProxyKernelBinding
	for _, b := range bindings {
		if !b.Enabled {
			continue
		}
		inRow, ok := inboundMap[b.TargetInboundID]
		if !ok || inRow.Enabled != 1 {
			continue
		}
		if err := static_proxy.ValidateTargetCompatibility(*k, inRow); err != nil {
			continue
		}
		if b.SourceType == model.StaticProxySourceTunnel {
			if b.SourceRelayID == nil || *b.SourceRelayID <= 0 {
				continue
			}
			rel, ok := relayMap[*b.SourceRelayID]
			if !ok || !rel.ForwardExists || rel.ForwardStatus != 1 {
				continue
			}
		}
		proxy, ok := proxyMap[b.StaticProxyID]
		if !ok || !static_proxy.IsProxyActive(&proxy, nowMs) {
			continue
		}

		proxyPass, err := box.Decrypt(proxy.PasswordCiphertext)
		if err != nil {
			return nil, fmt.Errorf("解密静态 IP #%d 密码失败: %w", proxy.ID, err)
		}
		credPass, err := box.Decrypt(b.CredentialCiphertext)
		if err != nil {
			return nil, fmt.Errorf("解密组合 #%d 凭据失败: %w", b.ID, err)
		}

		creds := []kernel.StaticProxyCredential{
			{
				UUID:      b.CredentialID,
				Password:  credPass,
				RouteUser: b.RouteUser,
			},
		}
		seenSub := make(map[int64]bool)
		for _, gid := range groupsByBinding[b.ID] {
			for _, sub := range subsByGroup[gid] {
				if seenSub[sub.ID] {
					continue
				}
				seenSub[sub.ID] = true
				u, p := static_proxy.DeriveSubscriptionCredential(credPass, sub.ID, sub.UUID, sub.Password)
				creds = append(creds, kernel.StaticProxyCredential{
					UUID:      u,
					Password:  p,
					RouteUser: static_proxy.SubscriptionRouteUser(b.ID, sub.ID),
				})
			}
		}

		if snapshot != nil && proxy.ExpiresAt != nil && *proxy.ExpiresAt > 0 &&
			(snapshot.ExpiresAt == nil || *proxy.ExpiresAt < *snapshot.ExpiresAt) {
			snapshot.ExpiresAt = proxy.ExpiresAt
		}
		udpEnabled := proxy.UDPEnabled && proxy.Protocol == model.StaticProxyProtocolSOCKS5
		out = append(out, kernel.StaticProxyKernelBinding{
			BindingID: b.ID,
			InboundID: b.TargetInboundID,
			Outbound: kernel.StaticProxyOutbound{
				ProxyID:    proxy.ID,
				Protocol:   proxy.Protocol,
				Host:       proxy.Host,
				Port:       proxy.Port,
				Username:   proxy.Username,
				Password:   proxyPass,
				UDPEnabled: udpEnabled,
			},
			Credentials: creds,
		})
	}
	return out, nil
}

type staticProxyApplySnapshot struct {
	Sync      *model.StaticProxyKernelSync
	ExpiresAt *int64
	Hash      string
}

func (h *Handler) staticProxyKernelDiagnosticsRestricted(kernelID int64) bool {
	sync, err := h.repo.GetStaticProxyKernelSync(kernelID)
	if err != nil || sync != nil {
		return true
	}
	bindings, err := h.repo.ListStaticProxyBindingsByKernel(kernelID)
	return err != nil || len(bindings) > 0
}

func (h *Handler) sanitizeStaticProxyKernelMessage(kernelID int64, msg string) string {
	if strings.TrimSpace(msg) == "" || !h.staticProxyKernelDiagnosticsRestricted(kernelID) {
		return msg
	}
	return staticProxyDiagnosticMessage(msg)
}

func staticProxyDiagnosticMessage(msg string) string {
	// Kernel diagnostics can contain complete config lines, including credentials
	// from previously applied revisions. Only expose panel-generated messages.
	switch msg {
	case "", "内核不存在", "内核配置未得到服务器确认", "服务器未在线":
		return msg
	default:
		return "服务器返回了内核诊断信息（已隐藏配置详情）"
	}
}

func (h *Handler) recordStaticProxyKernelApplyResult(snapshot staticProxyApplySnapshot, applyErr error) error {
	if snapshot.Sync == nil {
		return applyErr
	}
	rec := snapshot.Sync
	nowMs := time.Now().UnixMilli()
	if applyErr == nil {
		return h.repo.MarkStaticProxyKernelApplied(rec.KernelID, rec.DesiredRevision, snapshot.Hash, snapshot.ExpiresAt, nowMs)
	}
	errCode := "apply_failed"
	if strings.Contains(applyErr.Error(), "不在线") {
		errCode = "node_offline"
	}
	sanitized := h.sanitizeStaticProxyKernelMessage(rec.KernelID, applyErr.Error())
	backoff := time.Duration(1<<minInt(rec.AttemptCount, 5)) * 15 * time.Second
	_ = h.repo.MarkStaticProxyKernelFailed(rec.KernelID, rec.DesiredRevision, errCode, truncate(sanitized, 500), nowMs+backoff.Milliseconds(), nowMs)
	return errors.New(sanitized)
}

func (h *Handler) syncStaticProxyKernels(kernelIDs []int64) []string {
	seen := make(map[int64]bool, len(kernelIDs))
	var warnings []string
	for _, kid := range kernelIDs {
		if kid <= 0 || seen[kid] {
			continue
		}
		seen[kid] = true
		if err := h.applyKernel(kid, false); err != nil {
			warnings = append(warnings, h.sanitizeStaticProxyKernelMessage(kid, err.Error()))
		}
	}
	return warnings
}

func (h *Handler) runStaticProxySyncLoop(ctx context.Context) {
	defer h.jobsWG.Done()
	ticker := time.NewTicker(staticProxySyncLoopInterval)
	defer ticker.Stop()
	for {
		h.reconcileStaticProxySync(time.Now())
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func (h *Handler) reconcileStaticProxySync(now time.Time) {
	if h == nil || h.repo == nil {
		return
	}
	nowMs := now.UnixMilli()

	_ = h.repo.QueueExpiredStaticProxyKernels(nowMs)

	due, err := h.repo.ListDueStaticProxyKernelSyncs(nowMs)
	if err != nil || len(due) == 0 {
		return
	}
	for _, rec := range due {
		node, err := h.repo.GetNodeByID(rec.NodeID)
		if err != nil || node == nil || node.Status != 1 {
			continue
		}
		_ = h.applyKernel(rec.KernelID, false)
	}
}

// staticProxyGroupEndpoints resolves enabled static proxy bindings attached to
// group g into subscription endpoints. When sub != nil, enforces eligibility and
// derives subscription-specific credentials; when sub == nil (preview), uses
// placeholder/primary credentials.
func (h *Handler) staticProxyGroupEndpoints(g *model.NodeGroup, sub *model.Subscription, now time.Time) []kernel.Endpoint {
	if h == nil || h.repo == nil || g == nil || g.ID <= 0 {
		return nil
	}
	ids, err := h.repo.ListStaticProxyBindingIDsForGroup(g.ID)
	if err != nil {
		return nil
	}
	return h.staticProxyEndpointsForIDs(ids, sub, now)
}

func (h *Handler) loadNodeGroupStaticBindings(req *nodeGroupRequest) error {
	if req.StaticProxyBindingIDs != nil {
		ids := dedupePositiveIDs(req.StaticProxyBindingIDs)
		req.StaticProxyBindingIDs = append([]int64{}, ids...)
		return nil
	}
	if req.ID <= 0 {
		return nil
	}
	var err error
	req.StaticProxyBindingIDs, err = h.repo.ListStaticProxyBindingIDsForGroup(req.ID)
	return err
}

func (h *Handler) staticProxyEndpointsForIDs(ids []int64, sub *model.Subscription, now time.Time) []kernel.Endpoint {
	if len(ids) == 0 {
		return nil
	}
	if sub != nil {
		if ok, _ := static_proxy.SubscriptionEligibleForStaticProxy(sub, now); !ok {
			return nil
		}
	}
	wanted := make(map[int64]bool, len(ids))
	for _, id := range ids {
		wanted[id] = true
	}
	bindings, err := h.repo.ListStaticProxyBindings()
	if err != nil {
		return nil
	}
	proxies, err := h.repo.ListAllStaticProxies()
	if err != nil {
		return nil
	}
	proxyMap := make(map[int64]model.StaticProxy, len(proxies))
	for _, p := range proxies {
		proxyMap[p.ID] = p
	}
	box, err := h.staticProxySecretBox()
	if err != nil {
		return nil
	}

	nowMs := now.UnixMilli()
	var out []kernel.Endpoint
	for _, b := range bindings {
		if !wanted[b.ID] || !b.Enabled {
			continue
		}
		p, ok := proxyMap[b.StaticProxyID]
		if !ok || !static_proxy.IsProxyActive(&p, nowMs) {
			continue
		}
		credPass, err := box.Decrypt(b.CredentialCiphertext)
		if err != nil {
			continue
		}
		cred := kernel.StaticProxyCredential{
			UUID:      b.CredentialID,
			Password:  credPass,
			RouteUser: b.RouteUser,
		}
		if sub != nil {
			u, pw := static_proxy.DeriveSubscriptionCredential(credPass, sub.ID, sub.UUID, sub.Password)
			cred = kernel.StaticProxyCredential{
				UUID:      u,
				Password:  pw,
				RouteUser: static_proxy.SubscriptionRouteUser(b.ID, sub.ID),
			}
		}
		eps, _ := h.staticProxyEndpointsForBinding(&b, cred)
		out = append(out, eps...)
	}
	return out
}

func (h *Handler) staticProxyEndpointsForBinding(b *model.StaticProxyBinding, cred kernel.StaticProxyCredential) ([]kernel.Endpoint, string) {
	if h == nil || h.repo == nil || b == nil {
		return nil, "无效组合"
	}
	row, err := h.repo.GetNodeInbound(b.TargetInboundID)
	if err != nil || row == nil {
		return nil, "落地入站不存在"
	}
	if row.Enabled != 1 {
		return nil, "落地入站已禁用"
	}
	k, err := h.repo.GetNodeKernel(row.KernelID)
	if err != nil || k == nil {
		return nil, "落地内核不存在"
	}
	if err := static_proxy.ValidateTargetCompatibility(*k, *row); err != nil {
		return nil, err.Error()
	}
	in, err := inboundFromModel(*row)
	if err != nil {
		return nil, err.Error()
	}
	in = kernel.ApplyStaticProxyCredential(in, cred)
	pq := kernelSupportsPostQuantumReality(k)
	name := h.staticProxyPublicName(b)

	if b.SourceType == model.StaticProxySourceNode {
		if row.RelayOnly == 1 || (isLoopbackListen(row.Listen) && row.SharePort == 0) {
			return nil, "该直连入站仅允许中转连接"
		}
		node, _ := h.repo.GetNodeByID(row.NodeID)
		host := inboundShareAddress(row, node)
		if host == "" {
			return nil, "落地服务器没有可用地址"
		}
		return []kernel.Endpoint{{
			Name:                 name,
			Host:                 host,
			Port:                 effectiveSharePort(row),
			Inbound:              in,
			Direct:               true,
			PostQuantumReality:   pq,
			OrderKey:             fmt.Sprintf("spb:%d:direct", b.ID),
			StaticProxyBindingID: b.ID,
		}}, ""
	}

	if b.SourceRelayID == nil || *b.SourceRelayID <= 0 {
		return nil, "未关联中转线路"
	}
	relays, err := h.relayViews(b.TargetInboundID)
	if err != nil {
		return nil, err.Error()
	}
	var targetRelay *relayView
	for i := range relays {
		if relays[i].ID == *b.SourceRelayID {
			targetRelay = &relays[i]
			break
		}
	}
	if targetRelay == nil {
		return nil, "中转线路不存在"
	}
	if !targetRelay.ForwardExists || targetRelay.ForwardStatus != 1 {
		return nil, "中转转发已暂停或已删除"
	}
	if len(targetRelay.Entries) == 0 {
		return nil, "中转线路没有可用入口地址"
	}
	out := make([]kernel.Endpoint, 0, len(targetRelay.Entries))
	for i, entry := range targetRelay.Entries {
		entryName := name
		if len(targetRelay.Entries) > 1 {
			entryName = fmt.Sprintf("%s %d", name, i+1)
		}
		host := entry.Host
		if targetRelay.ShareHost != "" {
			host = targetRelay.ShareHost
		}
		out = append(out, kernel.Endpoint{
			Name:                 entryName,
			Host:                 host,
			Port:                 entry.Port,
			Inbound:              in,
			Direct:               false,
			RelayID:              targetRelay.ID,
			PostQuantumReality:   pq,
			OrderKey:             fmt.Sprintf("spb:%d:relay:%d:%s:%d", b.ID, targetRelay.ID, entry.Host, entry.Port),
			StaticProxyBindingID: b.ID,
		})
	}
	return out, ""
}

// staticProxyInboundIDsForGroups returns target inbound IDs of bindings linked
// to any of groupIDs so subscription/group saves push updated credentials.
func (h *Handler) staticProxyInboundIDsForGroups(groupIDs []int64) []int64 {
	if h == nil || h.repo == nil || len(groupIDs) == 0 {
		return nil
	}
	links, err := h.repo.ListAllStaticProxyBindingGroups()
	if err != nil || len(links) == 0 {
		return nil
	}
	groupSet := make(map[int64]bool, len(groupIDs))
	for _, gid := range groupIDs {
		groupSet[gid] = true
	}
	bindingSet := make(map[int64]bool)
	for _, l := range links {
		if groupSet[l.NodeGroupID] {
			bindingSet[l.BindingID] = true
		}
	}
	if len(bindingSet) == 0 {
		return nil
	}
	bindings, err := h.repo.ListStaticProxyBindings()
	if err != nil {
		return nil
	}
	var ids []int64
	seen := make(map[int64]bool)
	for _, b := range bindings {
		if bindingSet[b.ID] && b.TargetInboundID > 0 && !seen[b.TargetInboundID] {
			seen[b.TargetInboundID] = true
			ids = append(ids, b.TargetInboundID)
		}
	}
	sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
	return ids
}

// staticProxyInboundIDsForSub returns target inbound IDs for all bindings in
// the subscription's groups.
func (h *Handler) staticProxyInboundIDsForSub(s *model.Subscription) []int64 {
	if s == nil {
		return nil
	}
	return h.staticProxyInboundIDsForGroups(repo.ParseGroupIDs(s.GroupIDs))
}

func (h *Handler) checkInboundEditableWithStaticBindings(row *model.NodeInbound, kernelType string, newIn kernel.Inbound) string {
	if h == nil || h.repo == nil || row == nil || row.ID <= 0 {
		return ""
	}
	bindings, err := h.repo.ListStaticProxyBindingsByInbound(row.ID)
	if err != nil || len(bindings) == 0 {
		return ""
	}
	candidate := *row
	candidate.Protocol = newIn.Protocol
	candidate.Extra = string(newIn.Extra)
	if err := static_proxy.ValidateInboundCompatibility(kernelType, candidate); err != nil {
		return "该入站已绑定静态 IP 组合，无法改为当前配置：" + err.Error()
	}
	return ""
}

// BuildKernelPayloadForStaticProxyTest exposes buildKernelApplyPayload for
// contract tests outside the handler package.
func (h *Handler) BuildKernelPayloadForStaticProxyTest(k *model.NodeKernel) (map[string]interface{}, string, error) {
	return h.buildKernelApplyPayload(k)
}

// Legacy labels may include a previous upstream address after a hot rebind.
var staticProxyAddressLabel = regexp.MustCompile(`(?i)([a-z0-9_.-]+|\[[0-9a-f:]+\]):[0-9]+|(?:[0-9]{1,3}\.){3}[0-9]{1,3}|[0-9a-f]*::[0-9a-f:]+`)

func (h *Handler) staticProxyPublicName(b *model.StaticProxyBinding) string {
	fallback := fmt.Sprintf("Static-Binding-%d", b.ID)
	p, err := h.repo.GetStaticProxy(b.StaticProxyID)
	if err != nil || p == nil || staticProxyAddressLabel.MatchString(b.Name) {
		return fallback
	}
	box, err := h.staticProxySecretBox()
	if err != nil {
		return fallback
	}
	password, err := box.Decrypt(p.PasswordCiphertext)
	if err != nil {
		return fallback
	}
	for _, value := range []string{p.Host, p.Username, password} {
		if value != "" && strings.Contains(strings.ToLower(b.Name), strings.ToLower(value)) {
			return fallback
		}
	}
	return b.Name
}
