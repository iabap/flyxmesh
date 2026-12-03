package repo

import (
	"errors"
	"fmt"
	"sort"
	"strings"

	"go-backend/internal/static_proxy"
	"go-backend/internal/store/model"

	"gorm.io/gorm"
	"gorm.io/gorm/clause"
)

// StaticProxyListFilter filters the static proxy pool query.
type StaticProxyListFilter struct {
	Query       string
	Status      string
	Protocol    string
	CountryCode string
	Enabled     *bool
	Page        int
	PageSize    int
}

func (r *Repository) ListStaticProxies(filter StaticProxyListFilter) ([]model.StaticProxy, int64, error) {
	if r == nil || r.db == nil {
		return nil, 0, errors.New("repository not initialized")
	}
	q := r.db.Model(&model.StaticProxy{})
	if s := strings.TrimSpace(filter.Status); s != "" && s != "all" {
		q = q.Where("status = ?", s)
	}
	if p := strings.TrimSpace(filter.Protocol); p != "" && p != "all" {
		q = q.Where("protocol = ?", p)
	}
	if cc := strings.ToUpper(strings.TrimSpace(filter.CountryCode)); cc != "" {
		q = q.Where("country_code = ?", cc)
	}
	if filter.Enabled != nil {
		q = q.Where("enabled = ?", *filter.Enabled)
	}
	if kw := strings.TrimSpace(filter.Query); kw != "" {
		like := "%" + strings.ToLower(kw) + "%"
		q = q.Where(
			"LOWER(name) LIKE ? OR LOWER(host) LIKE ? OR LOWER(exit_ip) LIKE ? OR LOWER(region) LIKE ? OR LOWER(remark) LIKE ? OR LOWER(tags) LIKE ?",
			like, like, like, like, like, like,
		)
	}
	var total int64
	if err := q.Count(&total).Error; err != nil {
		return nil, 0, err
	}
	q = q.Order("id DESC")
	if filter.Page > 0 && filter.PageSize > 0 {
		q = q.Offset((filter.Page - 1) * filter.PageSize).Limit(filter.PageSize)
	}
	var rows []model.StaticProxy
	if err := q.Find(&rows).Error; err != nil {
		return nil, 0, err
	}
	return rows, total, nil
}

func (r *Repository) ListAllStaticProxies() ([]model.StaticProxy, error) {
	if r == nil || r.db == nil {
		return nil, errors.New("repository not initialized")
	}
	var rows []model.StaticProxy
	return rows, r.db.Order("id ASC").Find(&rows).Error
}

func (r *Repository) GetStaticProxy(id int64) (*model.StaticProxy, error) {
	if r == nil || r.db == nil {
		return nil, errors.New("repository not initialized")
	}
	var row model.StaticProxy
	err := r.db.Where("id = ?", id).First(&row).Error
	if errors.Is(err, gorm.ErrRecordNotFound) {
		return nil, nil
	}
	return &row, err
}

func (r *Repository) ListStaticProxiesByIDs(ids []int64) ([]model.StaticProxy, error) {
	if r == nil || r.db == nil {
		return nil, errors.New("repository not initialized")
	}
	if len(ids) == 0 {
		return nil, nil
	}
	var rows []model.StaticProxy
	return rows, r.db.Where("id IN ?", ids).Order("id ASC").Find(&rows).Error
}

func (r *Repository) CreateStaticProxy(p *model.StaticProxy) error {
	if r == nil || r.db == nil {
		return errors.New("repository not initialized")
	}
	return r.db.Create(p).Error
}

func (r *Repository) CreateStaticProxiesTx(items []*model.StaticProxy) error {
	if r == nil || r.db == nil {
		return errors.New("repository not initialized")
	}
	if len(items) == 0 {
		return nil
	}
	return r.db.Transaction(func(tx *gorm.DB) error {
		for _, p := range items {
			if err := tx.Create(p).Error; err != nil {
				return err
			}
		}
		return nil
	})
}

func (r *Repository) UpdateStaticProxyTx(p *model.StaticProxy, configChanged, connectionChanged bool, now int64) ([]int64, error) {
	var kernelIDs []int64
	err := r.db.Transaction(func(tx *gorm.DB) error {
		fields := map[string]interface{}{
			"name": p.Name, "protocol": p.Protocol, "host": p.Host, "port": p.Port,
			"username": p.Username, "password_ciphertext": p.PasswordCiphertext, "udp_enabled": p.UDPEnabled,
			"country_code": p.CountryCode, "region": p.Region, "tags": p.Tags, "expires_at": p.ExpiresAt,
			"remark": p.Remark, "enabled": p.Enabled, "updated_at": now, "revision": gorm.Expr("revision + 1"),
		}
		if connectionChanged {
			fields["status"], fields["probe_reason"], fields["exit_ip"] = model.StaticProxyStatusUnknown, "", ""
			fields["latency_ms"], fields["last_checked_at"] = nil, nil
		}
		res := tx.Model(&model.StaticProxy{}).Where("id = ? AND revision = ?", p.ID, p.Revision).Updates(fields)
		if err := checkStaticProxyUpdate(tx, res, &model.StaticProxy{}, p.ID); err != nil {
			return err
		}
		if !configChanged {
			return nil
		}
		var err error
		kernelIDs, err = markStaticProxyBindingsPendingTx(tx, "static_proxy_id = ?", []interface{}{p.ID}, now)
		return err
	})
	return kernelIDs, err
}

func checkStaticProxyUpdate(tx, res *gorm.DB, row interface{}, id int64) error {
	if res.Error != nil {
		return res.Error
	}
	if res.RowsAffected != 0 {
		return nil
	}
	if err := tx.Where("id = ?", id).Take(row).Error; errors.Is(err, gorm.ErrRecordNotFound) {
		return errors.New("记录不存在")
	} else if err != nil {
		return err
	}
	return errors.New("记录已被修改，请刷新后重试")
}

// Lock the proxy row until the binding change commits. Deletion takes the
// same lock before counting references.
func lockStaticProxyTx(tx *gorm.DB, id int64, active bool, now int64) error {
	var p model.StaticProxy
	err := tx.Clauses(clause.Locking{Strength: "UPDATE"}).Where("id = ?", id).Take(&p).Error
	if errors.Is(err, gorm.ErrRecordNotFound) {
		return errors.New("静态 IP 不存在")
	}
	if err != nil {
		return err
	}
	if active && (!p.Enabled || p.ExpiresAt != nil && *p.ExpiresAt > 0 && *p.ExpiresAt <= now) {
		return errors.New("静态 IP 已停用或到期")
	}
	return nil
}

// UpdateStaticProxyProbeIfRevision stores probe telemetry only when the record's
// revision still matches, preventing an older in-flight probe from overwriting
// newer proxy edits.
func (r *Repository) UpdateStaticProxyProbeIfRevision(id, revision int64, status, exitIP string, latencyMs *int64, reason string, checkedAt int64) (bool, error) {
	if r == nil || r.db == nil {
		return false, errors.New("repository not initialized")
	}
	fields := map[string]interface{}{
		"status":          status,
		"probe_reason":    reason,
		"last_checked_at": checkedAt,
		"updated_at":      checkedAt,
	}
	fields["exit_ip"] = exitIP
	if latencyMs != nil {
		fields["latency_ms"] = *latencyMs
	} else {
		fields["latency_ms"] = nil
	}
	res := r.db.Model(&model.StaticProxy{}).Where("id = ? AND revision = ? AND (last_checked_at IS NULL OR last_checked_at < ?)", id, revision, checkedAt).Updates(fields)
	return res.RowsAffected > 0, res.Error
}

func (r *Repository) CountStaticProxyBindingsByProxy() (map[int64]int64, error) {
	if r == nil || r.db == nil {
		return nil, errors.New("repository not initialized")
	}
	type countRow struct {
		StaticProxyID int64 `gorm:"column:static_proxy_id"`
		Cnt           int64 `gorm:"column:cnt"`
	}
	var rows []countRow
	err := r.db.Model(&model.StaticProxyBinding{}).
		Select("static_proxy_id, COUNT(*) AS cnt").
		Group("static_proxy_id").
		Scan(&rows).Error
	if err != nil {
		return nil, err
	}
	out := make(map[int64]int64, len(rows))
	for _, row := range rows {
		out[row.StaticProxyID] = row.Cnt
	}
	return out, nil
}

func (r *Repository) DeleteStaticProxyIfUnused(id int64) (int64, error) {
	if r == nil || r.db == nil {
		return 0, errors.New("repository not initialized")
	}
	var bindingCount int64
	err := r.db.Transaction(func(tx *gorm.DB) error {
		if err := lockStaticProxyTx(tx, id, false, 0); err != nil {
			return err
		}
		if err := tx.Model(&model.StaticProxyBinding{}).Where("static_proxy_id = ?", id).Count(&bindingCount).Error; err != nil {
			return err
		}
		if bindingCount > 0 {
			return nil
		}
		return tx.Where("id = ?", id).Delete(&model.StaticProxy{}).Error
	})
	return bindingCount, err
}

// ---- Bindings ----

func (r *Repository) ListStaticProxyBindings() ([]model.StaticProxyBinding, error) {
	if r == nil || r.db == nil {
		return nil, errors.New("repository not initialized")
	}
	var rows []model.StaticProxyBinding
	return rows, r.db.Order("sort_order ASC, id ASC").Find(&rows).Error
}

func (r *Repository) ListStaticProxyBindingsByKernel(kernelID int64) ([]model.StaticProxyBinding, error) {
	if r == nil || r.db == nil {
		return nil, errors.New("repository not initialized")
	}
	var rows []model.StaticProxyBinding
	return rows, r.db.Where("target_kernel_id = ?", kernelID).Order("sort_order ASC, id ASC").Find(&rows).Error
}

func (r *Repository) ListStaticProxyBindingsByProxy(proxyID int64) ([]model.StaticProxyBinding, error) {
	if r == nil || r.db == nil {
		return nil, errors.New("repository not initialized")
	}
	var rows []model.StaticProxyBinding
	return rows, r.db.Where("static_proxy_id = ?", proxyID).Order("sort_order ASC, id ASC").Find(&rows).Error
}

func (r *Repository) ListStaticProxyBindingsByInbound(inboundID int64) ([]model.StaticProxyBinding, error) {
	if r == nil || r.db == nil {
		return nil, errors.New("repository not initialized")
	}
	var rows []model.StaticProxyBinding
	return rows, r.db.Where("target_inbound_id = ?", inboundID).Order("sort_order ASC, id ASC").Find(&rows).Error
}

func (r *Repository) GetStaticProxyBinding(id int64) (*model.StaticProxyBinding, error) {
	if r == nil || r.db == nil {
		return nil, errors.New("repository not initialized")
	}
	var row model.StaticProxyBinding
	err := r.db.Where("id = ?", id).First(&row).Error
	if errors.Is(err, gorm.ErrRecordNotFound) {
		return nil, nil
	}
	return &row, err
}

func (r *Repository) GetStaticProxyBindingByTokenHash(tokenHash string) (*model.StaticProxyBinding, error) {
	if r == nil || r.db == nil {
		return nil, errors.New("repository not initialized")
	}
	var row model.StaticProxyBinding
	err := r.db.Where("export_token_hash = ?", tokenHash).First(&row).Error
	if errors.Is(err, gorm.ErrRecordNotFound) {
		return nil, nil
	}
	return &row, err
}

// CreateStaticProxyBindingTx inserts a binding, assigns its canonical
// static-bind-{id} route_user, attaches initial groups, and marks target kernel sync.
func (r *Repository) CreateStaticProxyBindingTx(b *model.StaticProxyBinding, groupIDs []int64, now int64) error {
	if r == nil || r.db == nil {
		return errors.New("repository not initialized")
	}
	return r.db.Transaction(func(tx *gorm.DB) error {
		if err := lockStaticProxyTargetTx(tx, b); err != nil {
			return err
		}
		if err := lockStaticProxyTx(tx, b.StaticProxyID, true, now); err != nil {
			return err
		}
		if b.RouteUser == "" {
			b.RouteUser = "static-bind-tmp-" + b.CredentialID
		}
		if err := tx.Create(b).Error; err != nil {
			return err
		}
		canonicalUser := fmt.Sprintf("static-bind-%d", b.ID)
		if b.RouteUser != canonicalUser {
			if err := tx.Model(&model.StaticProxyBinding{}).Where("id = ?", b.ID).Update("route_user", canonicalUser).Error; err != nil {
				return err
			}
			b.RouteUser = canonicalUser
		}
		if err := setStaticProxyBindingGroupsTx(tx, b.ID, groupIDs, now); err != nil {
			return err
		}
		return markStaticProxyKernelPendingTx(tx, b.TargetKernelID, b.TargetNodeID, now)
	})
}

func (r *Repository) UpdateStaticProxyBindingTx(b *model.StaticProxyBinding, proxyChanged bool, groupIDs []int64, kernelNodes map[int64]int64, now int64) error {
	return r.db.Transaction(func(tx *gorm.DB) error {
		if err := lockStaticProxyTargetTx(tx, b); err != nil {
			return err
		}
		if err := lockStaticProxyTx(tx, b.StaticProxyID, proxyChanged, now); err != nil {
			return err
		}
		fields := map[string]interface{}{
			"name": b.Name, "static_proxy_id": b.StaticProxyID, "source_type": b.SourceType,
			"source_id": b.SourceID, "source_relay_id": b.SourceRelayID, "target_node_id": b.TargetNodeID,
			"target_kernel_id": b.TargetKernelID, "target_inbound_id": b.TargetInboundID,
			"enabled": b.Enabled, "sort_order": b.SortOrder, "updated_at": now,
		}
		if err := updateStaticProxyBindingTx(tx, b, fields); err != nil {
			return err
		}
		if groupIDs != nil {
			if err := setStaticProxyBindingGroupsTx(tx, b.ID, groupIDs, now); err != nil {
				return err
			}
		}
		return markStaticProxyKernelsPendingTx(tx, kernelNodes, now)
	})
}

func updateStaticProxyBindingTx(tx *gorm.DB, b *model.StaticProxyBinding, fields map[string]interface{}) error {
	fields["config_revision"] = gorm.Expr("config_revision + 1")
	res := tx.Model(&model.StaticProxyBinding{}).Where("id = ? AND config_revision = ?", b.ID, b.ConfigRevision).Updates(fields)
	return checkStaticProxyUpdate(tx, res, &model.StaticProxyBinding{}, b.ID)
}

func (r *Repository) SetStaticProxyBindingEnabled(b *model.StaticProxyBinding, enabled bool, now int64) error {
	return r.db.Transaction(func(tx *gorm.DB) error {
		if enabled {
			if err := lockStaticProxyTargetTx(tx, b); err != nil {
				return err
			}
		}
		if err := updateStaticProxyBindingTx(tx, b, map[string]interface{}{"enabled": enabled, "updated_at": now}); err != nil {
			return err
		}
		return markStaticProxyKernelPendingTx(tx, b.TargetKernelID, b.TargetNodeID, now)
	})
}

func (r *Repository) SetStaticProxyBindingToken(b *model.StaticProxyBinding, hash *string, now int64) error {
	res := r.db.Model(&model.StaticProxyBinding{}).
		Where("id = ? AND config_revision = ?", b.ID, b.ConfigRevision).
		Updates(map[string]interface{}{"export_token_hash": hash, "updated_at": now, "config_revision": gorm.Expr("config_revision + 1")})
	return checkStaticProxyUpdate(r.db, res, &model.StaticProxyBinding{}, b.ID)
}

func (r *Repository) RebindStaticProxyBindingTx(b *model.StaticProxyBinding, newProxyID, now int64) error {
	return r.db.Transaction(func(tx *gorm.DB) error {
		if err := lockStaticProxyTargetTx(tx, b); err != nil {
			return err
		}
		if err := lockStaticProxyTx(tx, newProxyID, true, now); err != nil {
			return err
		}
		if err := updateStaticProxyBindingTx(tx, b, map[string]interface{}{"static_proxy_id": newProxyID, "updated_at": now}); err != nil {
			return err
		}
		return markStaticProxyKernelPendingTx(tx, b.TargetKernelID, b.TargetNodeID, now)
	})
}

func (r *Repository) DeleteStaticProxyBindingTx(b *model.StaticProxyBinding, now int64) error {
	return r.db.Transaction(func(tx *gorm.DB) error {
		res := tx.Where("id = ? AND config_revision = ?", b.ID, b.ConfigRevision).Delete(&model.StaticProxyBinding{})
		if err := checkStaticProxyUpdate(tx, res, &model.StaticProxyBinding{}, b.ID); err != nil {
			return err
		}
		if err := tx.Where("binding_id = ?", b.ID).Delete(&model.StaticProxyBindingGroup{}).Error; err != nil {
			return err
		}
		return markStaticProxyKernelPendingTx(tx, b.TargetKernelID, b.TargetNodeID, now)
	})
}

// ---- Binding <-> NodeGroup associations ----

func (r *Repository) ListAllStaticProxyBindingGroups() ([]model.StaticProxyBindingGroup, error) {
	if r == nil || r.db == nil {
		return nil, errors.New("repository not initialized")
	}
	var rows []model.StaticProxyBindingGroup
	return rows, r.db.Order("node_group_id ASC, binding_id ASC").Find(&rows).Error
}

func (r *Repository) SetStaticProxyBindingGroupsTx(b *model.StaticProxyBinding, groupIDs []int64, now int64) error {
	return r.db.Transaction(func(tx *gorm.DB) error {
		if err := updateStaticProxyBindingTx(tx, b, map[string]interface{}{"updated_at": now}); err != nil {
			return err
		}
		if err := setStaticProxyBindingGroupsTx(tx, b.ID, groupIDs, now); err != nil {
			return err
		}
		return markStaticProxyKernelPendingTx(tx, b.TargetKernelID, b.TargetNodeID, now)
	})
}

func setStaticProxyBindingGroupsTx(tx *gorm.DB, bindingID int64, groupIDs []int64, now int64) error {
	if err := tx.Where("binding_id = ?", bindingID).Delete(&model.StaticProxyBindingGroup{}).Error; err != nil {
		return err
	}
	for _, gid := range groupIDs {
		if gid <= 0 {
			continue
		}
		link := model.StaticProxyBindingGroup{BindingID: bindingID, NodeGroupID: gid, CreatedAt: now}
		if err := tx.Clauses(clause.OnConflict{DoNothing: true}).Create(&link).Error; err != nil {
			return err
		}
	}
	return nil
}

// ---- Kernel Sync Tracking ----

func markStaticProxyKernelPendingTx(tx *gorm.DB, kernelID, nodeID, now int64) error {
	if kernelID <= 0 {
		return nil
	}
	row := model.StaticProxyKernelSync{KernelID: kernelID, NodeID: nodeID, DesiredRevision: 1,
		Status: model.StaticProxySyncPending, NextRetryAt: &now, UpdatedAt: now}
	return tx.Clauses(clause.OnConflict{
		Columns: []clause.Column{{Name: "kernel_id"}},
		DoUpdates: clause.Assignments(map[string]interface{}{
			"desired_revision": gorm.Expr("static_proxy_kernel_sync.desired_revision + 1"),
			"status":           model.StaticProxySyncPending, "next_retry_at": now, "updated_at": now, "attempt_count": 0,
		}),
	}).Create(&row).Error
}

func markStaticProxyKernelsPendingTx(tx *gorm.DB, kernelNodes map[int64]int64, now int64) error {
	ids := make([]int64, 0, len(kernelNodes))
	for id := range kernelNodes {
		ids = append(ids, id)
	}
	sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
	for _, id := range ids {
		if err := markStaticProxyKernelPendingTx(tx, id, kernelNodes[id], now); err != nil {
			return err
		}
	}
	return nil
}

func markStaticProxyBindingsPendingTx(tx *gorm.DB, condition string, args []interface{}, now int64) ([]int64, error) {
	var rows []model.StaticProxyBinding
	if err := tx.Select("target_kernel_id", "target_node_id").Where(condition, args...).Find(&rows).Error; err != nil {
		return nil, err
	}
	nodes := make(map[int64]int64, len(rows))
	var ids []int64
	for _, b := range rows {
		if _, seen := nodes[b.TargetKernelID]; !seen {
			ids = append(ids, b.TargetKernelID)
		}
		nodes[b.TargetKernelID] = b.TargetNodeID
	}
	return ids, markStaticProxyKernelsPendingTx(tx, nodes, now)
}

func (r *Repository) MarkStaticProxyKernelsPending(kernelNodes map[int64]int64, now int64) error {
	return r.db.Transaction(func(tx *gorm.DB) error {
		return markStaticProxyKernelsPendingTx(tx, kernelNodes, now)
	})
}

func (r *Repository) ListStaticProxyKernelSyncs() ([]model.StaticProxyKernelSync, error) {
	if r == nil || r.db == nil {
		return nil, errors.New("repository not initialized")
	}
	var rows []model.StaticProxyKernelSync
	return rows, r.db.Order("kernel_id ASC").Find(&rows).Error
}

func (r *Repository) GetStaticProxyKernelSync(kernelID int64) (*model.StaticProxyKernelSync, error) {
	if r == nil || r.db == nil {
		return nil, errors.New("repository not initialized")
	}
	var row model.StaticProxyKernelSync
	err := r.db.Where("kernel_id = ?", kernelID).First(&row).Error
	if errors.Is(err, gorm.ErrRecordNotFound) {
		return nil, nil
	}
	return &row, err
}

func (r *Repository) ListDueStaticProxyKernelSyncs(nowMs int64) ([]model.StaticProxyKernelSync, error) {
	if r == nil || r.db == nil {
		return nil, errors.New("repository not initialized")
	}
	var rows []model.StaticProxyKernelSync
	err := r.db.Where(
		"(status IN ? OR applied_revision < desired_revision) AND (next_retry_at IS NULL OR next_retry_at <= ?)",
		[]string{model.StaticProxySyncPending, model.StaticProxySyncFailed},
		nowMs,
	).Order("updated_at ASC").Find(&rows).Error
	return rows, err
}

func (r *Repository) MarkStaticProxyKernelApplied(kernelID, revision int64, appliedHash string, expiresAt *int64, nowMs int64) error {
	return r.db.Model(&model.StaticProxyKernelSync{}).
		Where("kernel_id = ? AND applied_revision <= ? AND desired_revision >= ?", kernelID, revision, revision).
		Updates(map[string]interface{}{
			"applied_revision": revision, "applied_hash": appliedHash, "applied_expires_at": expiresAt, "applied_snapshot_known": true,
			"status":     gorm.Expr("CASE WHEN desired_revision = ? THEN ? ELSE ? END", revision, model.StaticProxySyncApplied, model.StaticProxySyncPending),
			"error_code": "", "error_message": "", "attempt_count": 0, "next_retry_at": nil, "updated_at": nowMs,
		}).Error
}

func (r *Repository) MarkStaticProxyKernelFailed(kernelID, revision int64, errCode, errMsg string, nextRetryAt, nowMs int64) error {
	return r.db.Model(&model.StaticProxyKernelSync{}).
		Where("kernel_id = ? AND desired_revision = ?", kernelID, revision).
		Updates(map[string]interface{}{
			"status": model.StaticProxySyncFailed, "error_code": errCode, "error_message": errMsg,
			"attempt_count": gorm.Expr("attempt_count + 1"), "next_retry_at": nextRetryAt, "updated_at": nowMs,
		}).Error
}

// Queue expiry once per acknowledged payload. Keep its bound until the
// replacement payload is acknowledged, including across failed retries.
func (r *Repository) QueueExpiredStaticProxyKernels(now int64) error {
	return r.db.Model(&model.StaticProxyKernelSync{}).
		Where("status = ? AND (applied_snapshot_known = ? OR (applied_expires_at > 0 AND applied_expires_at <= ?))", model.StaticProxySyncApplied, false, now).
		Updates(map[string]interface{}{
			"desired_revision": gorm.Expr("desired_revision + 1"), "status": model.StaticProxySyncPending,
			"next_retry_at": now, "updated_at": now,
		}).Error
}

func (r *Repository) ListAllNodes() ([]model.Node, error) {
	if r == nil || r.db == nil {
		return nil, errors.New("repository not initialized")
	}
	var rows []model.Node
	return rows, r.db.Order("inx ASC, id ASC").Find(&rows).Error
}

func (r *Repository) ListAllTunnels() ([]model.Tunnel, error) {
	if r == nil || r.db == nil {
		return nil, errors.New("repository not initialized")
	}
	var rows []model.Tunnel
	return rows, r.db.Order("inx ASC, id ASC").Find(&rows).Error
}

func markStaticSubscriptionGroupsPendingTx(tx *gorm.DB, now int64, groups ...string) error {
	var ids []int64
	for _, group := range groups {
		ids = append(ids, ParseGroupIDs(group)...)
	}
	if len(ids) == 0 {
		return nil
	}
	links := tx.Model(&model.StaticProxyBindingGroup{}).Select("binding_id").Where("node_group_id IN ?", ids)
	_, err := markStaticProxyBindingsPendingTx(tx, "id IN (?)", []interface{}{links}, now)
	return err
}

func markStaticForwardKernelsPendingTx(tx *gorm.DB, forwardID, now int64) error {
	relays := tx.Model(&model.NodeInboundRelay{}).Select("id").Where("forward_id = ?", forwardID)
	_, err := markStaticProxyBindingsPendingTx(tx, "source_relay_id IN (?)", []interface{}{relays}, now)
	return err
}

func deleteStaticProxyBindingsWhereTx(tx *gorm.DB, condition string, value int64) error {
	bindings := tx.Model(&model.StaticProxyBinding{}).Select("id").Where(condition, value)
	if err := tx.Where("binding_id IN (?)", bindings).Delete(&model.StaticProxyBindingGroup{}).Error; err != nil {
		return err
	}
	return tx.Where(condition, value).Delete(&model.StaticProxyBinding{}).Error
}

func (r *Repository) ListStaticProxyBindingIDsForGroup(groupID int64) ([]int64, error) {
	ids := []int64{}
	err := r.db.Model(&model.StaticProxyBindingGroup{}).
		Where("node_group_id = ?", groupID).Order("binding_id").Pluck("binding_id", &ids).Error
	return ids, err
}

func (r *Repository) SaveNodeGroupWithStaticBindings(g *model.NodeGroup, bindingIDs []int64) ([]int64, error) {
	var kernels []int64
	err := r.db.Transaction(func(tx *gorm.DB) error {
		if err := tx.Save(g).Error; err != nil {
			return err
		}
		if bindingIDs == nil {
			return nil
		}
		var previous []int64
		if err := tx.Model(&model.StaticProxyBindingGroup{}).Where("node_group_id = ?", g.ID).Pluck("binding_id", &previous).Error; err != nil {
			return err
		}
		if err := tx.Where("node_group_id = ?", g.ID).Delete(&model.StaticProxyBindingGroup{}).Error; err != nil {
			return err
		}
		// Lock existing bindings so a concurrent delete cannot orphan the links.
		var bindings []model.StaticProxyBinding
		if len(bindingIDs) > 0 {
			if err := tx.Clauses(clause.Locking{Strength: "UPDATE"}).Where("id IN ?", bindingIDs).Order("id").Find(&bindings).Error; err != nil {
				return err
			}
			if len(bindings) != len(bindingIDs) {
				return errors.New("部分静态 IP 组合不存在")
			}
		}
		for _, b := range bindings {
			if err := tx.Create(&model.StaticProxyBindingGroup{BindingID: b.ID, NodeGroupID: g.ID, CreatedAt: g.UpdatedTime}).Error; err != nil {
				return err
			}
		}
		ids := append(previous, bindingIDs...)
		if len(ids) == 0 {
			return nil
		}
		var err error
		kernels, err = markStaticProxyBindingsPendingTx(tx, "id IN ?", []interface{}{ids}, g.UpdatedTime)
		return err
	})
	return kernels, err
}

func lockStaticProxyTargetTx(tx *gorm.DB, b *model.StaticProxyBinding) error {
	lock := clause.Locking{Strength: "UPDATE"}
	var k model.NodeKernel
	if err := tx.Clauses(lock).Take(&k, b.TargetKernelID).Error; err != nil {
		return fmt.Errorf("读取落地内核: %w", err)
	}
	var in model.NodeInbound
	if err := tx.Clauses(lock).Where("kernel_id = ? AND node_id = ?", b.TargetKernelID, b.TargetNodeID).
		Take(&in, b.TargetInboundID).Error; err != nil {
		return fmt.Errorf("读取落地入站: %w", err)
	}
	return static_proxy.ValidateTargetCompatibility(k, in)
}
