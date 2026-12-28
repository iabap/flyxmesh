package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"math"
	"mime"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"
)

const maxYAML = 8 << 20

type subscriptionMeta struct {
	UploadBytes         *int64   `json:"upload_bytes,omitempty"`
	DownloadBytes       *int64   `json:"download_bytes,omitempty"`
	TotalBytes          *int64   `json:"total_bytes,omitempty"`
	ExpireTime          *int64   `json:"expire_time,omitempty"`
	UpdateIntervalHours float64  `json:"update_interval_hours,omitempty"`
	Notices             []string `json:"notices,omitempty"`
}

func withSubscriptionHeaders(meta *subscriptionMeta, headers http.Header) *subscriptionMeta {
	var result subscriptionMeta
	if meta != nil {
		result = *meta
	}
	fields := map[string]**int64{
		"upload": &result.UploadBytes, "download": &result.DownloadBytes,
		"total": &result.TotalBytes, "expire": &result.ExpireTime,
	}
	for _, item := range strings.Split(strings.Join(headers.Values("Subscription-Userinfo"), ";"), ";") {
		key, raw, ok := strings.Cut(item, "=")
		field := fields[strings.ToLower(strings.TrimSpace(key))]
		n, err := strconv.ParseInt(strings.TrimSpace(raw), 10, 64)
		if ok && field != nil && *field == nil && err == nil && n >= 0 {
			*field = &n
		}
	}
	if hours, err := strconv.ParseFloat(strings.TrimSpace(headers.Get("Profile-Update-Interval")), 64); err == nil &&
		result.UpdateIntervalHours <= 0 && hours > 0 && !math.IsInf(hours, 0) {
		result.UpdateIntervalHours = hours
	}
	if result.UploadBytes == nil && result.DownloadBytes == nil && result.TotalBytes == nil &&
		result.ExpireTime == nil && result.UpdateIntervalHours == 0 && len(result.Notices) == 0 {
		return nil
	}
	return &result
}

func (f Feed) syncInterval() time.Duration {
	if f.Meta == nil || !(f.Meta.UpdateIntervalHours > 0) {
		return 12 * time.Hour
	}
	return time.Duration(math.Min(math.Max(f.Meta.UpdateIntervalHours, 1.0/60), 8760) * float64(time.Hour))
}

func feedID(prefix, key string) string {
	h := sha256.Sum256([]byte(prefix + key))
	return hex.EncodeToString(h[:16])
}

func subscriptionURL(link string) (*url.URL, error) {
	link = strings.TrimSpace(link)
	u, err := url.Parse(link)
	if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Hostname() == "" || u.User != nil ||
		strings.HasSuffix(u.Host, ":") || strings.Contains(link, "\\") ||
		strings.ContainsFunc(link, unicode.IsSpace) || strings.ContainsFunc(link, unicode.IsControl) {
		return nil, errors.New("请填写不含用户名和密码的完整 HTTP(S) 链接")
	}
	if value := u.Port(); value != "" {
		if port, err := strconv.ParseUint(value, 10, 16); err != nil || port == 0 {
			return nil, errors.New("订阅链接的端口应在 1 到 65535 之间")
		}
	}
	u.Fragment = ""
	return u, nil
}

func flyxURL(u *url.URL, format string) string {
	copy := *u
	query := copy.Query()
	query.Set("format", format)
	copy.RawQuery = query.Encode()
	return copy.String()
}

func isFLYXURL(u *url.URL) bool {
	return strings.EqualFold(u.Query().Get("format"), "pxlocal") ||
		strings.Contains(u.Path, "/open_api/sub/") || strings.Contains(u.Path, "/open_api/static-proxy-sub/")
}

type pullError struct {
	code   int
	reason string
}

func (e *pullError) Error() string { return e.reason }

func subscriptionStatusMessage(status int) string {
	var reason string
	switch {
	case status == http.StatusTooManyRequests:
		reason = "同步过于频繁，请稍后重试"
	case status == http.StatusNotFound || status == http.StatusGone:
		reason = "找不到订阅，请核对地址或重新获取链接"
	case status == http.StatusRequestTimeout || status == http.StatusGatewayTimeout:
		reason = "订阅服务响应超时，请稍后重试"
	case status >= 500:
		reason = "订阅服务暂不可用，请稍后重试"
	default:
		reason = "订阅拉取失败"
	}
	return fmt.Sprintf("%s（HTTP %d）", reason, status)
}

func subscriptionNetworkError(err error) error {
	var dns *net.DNSError
	var certificate *tls.CertificateVerificationError
	var network net.Error
	switch {
	case errors.As(err, &certificate):
		return errors.New("订阅证书验证失败，请核对地址和设备时间")
	case errors.As(err, &network) && network.Timeout():
		return errors.New("订阅下载超时，请检查网络后重试")
	case errors.As(err, &dns):
		return errors.New("无法解析订阅域名，请检查地址和 DNS 设置")
	default:
		return errors.New("无法连接订阅服务，请检查网络和订阅地址")
	}
}

// The panel returns a short denial in Chinese, sometimes including "IP" or a
// local unlock time. Do not persist arbitrary server text (links or credentials).
var panelDenial = regexp.MustCompile("^⚠️ (?:[\\p{Han} ，。、！]|IP)+(?:[0-2][0-9]:[0-5][0-9])?$")

func pullSubscription(ctx context.Context, link, format string, limit int64) ([]byte, http.Header, error) {
	client := &http.Client{
		Timeout: 15 * time.Second, Transport: &http.Transport{DisableKeepAlives: true},
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			previous := via[len(via)-1].URL
			if len(via) >= 5 || req.URL.User != nil ||
				(req.URL.Scheme != previous.Scheme && req.URL.Scheme != "https") ||
				(req.URL.Host != previous.Host && (format != "" || req.URL.Scheme != "https")) {
				return http.ErrUseLastResponse
			}
			req.Header.Del("Referer")
			return nil
		},
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, link, nil)
	if err != nil {
		return nil, nil, errors.New("订阅链接格式无效")
	}
	agent := "FlyxMesh/1 Mihomo"
	if format != "" {
		req.Header.Set("X-Flyxmesh-Subscription", "1")
	}
	switch format {
	case "pxlocal":
		agent = "PxLocal/1"
	case "singbox":
		agent = "FlyxMesh/1 sing-box/1.14.7"
	}
	req.Header.Set("User-Agent", agent)
	res, err := client.Do(req)
	if err != nil {
		return nil, nil, subscriptionNetworkError(err)
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		reason := subscriptionStatusMessage(res.StatusCode)
		if res.StatusCode == http.StatusForbidden && format != "" {
			body, _ := io.ReadAll(io.LimitReader(res.Body, 512))
			msg := strings.TrimSpace(string(body))
			if panelDenial.MatchString(msg) {
				reason = msg
			}
		}
		return nil, res.Header, &pullError{res.StatusCode, reason}
	}
	body, err := io.ReadAll(io.LimitReader(res.Body, limit+1))
	if err != nil {
		var network net.Error
		if errors.As(err, &network) && network.Timeout() {
			return nil, res.Header, subscriptionNetworkError(err)
		}
		return nil, res.Header, errors.New("订阅下载中断，请重新同步")
	}
	if int64(len(body)) > limit {
		return nil, res.Header, fmt.Errorf("订阅文件超过 %d MiB", limit>>20)
	}
	return body, res.Header, nil
}

func fetchFLYX(ctx context.Context, link string) (subscription, string, error) {
	u, err := subscriptionURL(link)
	if err != nil {
		return subscription{}, "", err
	}
	link = flyxURL(u, "pxlocal")
	body, headers, err := pullSubscription(ctx, link, "pxlocal", maxJSON)
	sub := subscription{}
	if err == nil {
		sub, err = parseSubscription(bytes.NewReader(body))
	}
	sub.Meta = withSubscriptionHeaders(sub.Meta, headers)
	return sub, link, err
}

func (a *app) importFeed(ctx context.Context, action string, input actionInput) error {
	feed := Feed{Kind: input.Kind}
	var source *Feed
	var adding *newSubscription
	var sub subscription
	var bodies feedBodies
	var fetchErr error
	var replaceNodes bool
	now := time.Now()

	switch action {
	case "import-flyx", "import-mihomo", "import-singbox", "import-xray":
		return a.importOffline(ctx, strings.TrimPrefix(action, "import-"), input)
	case "subscribe", "sync":
		if action == "sync" {
			cfg, _ := a.routing()
			var exists bool
			feed, exists = cfg.feed(input.ID)
			if !exists || feed.URL == "" {
				return errors.New("此订阅没有在线同步链接")
			}
			previous := feed
			source = &previous
		} else {
			feed.URL = input.Link
			feed.AutoSync = true
		}
		u, err := subscriptionURL(feed.URL)
		if err != nil {
			return err
		}
		if feed.Kind == "" || feed.Kind == "auto" {
			feed.Kind = "mihomo"
			if isFLYXURL(u) {
				feed.Kind = "flyx"
			}
		}
		if feed.Kind != "flyx" && feed.Kind != "mihomo" {
			return errors.New("无效的订阅链接类型")
		}
		feed.URL = u.String()
		key := "mihomo-url:"
		if feed.Kind == "flyx" {
			feed.URL = flyxURL(u, "pxlocal")
			key = "url:"
		}
		if feed.ID == "" {
			feed.ID = feedID(key, feed.URL)
		}
		if source == nil {
			a.mu.Lock()
			if existing, ok := a.cfg.feed(feed.ID); ok {
				source = &existing
			} else {
				adding = &newSubscription{first: a.canActivateFirstFeedLocked(), revision: a.revision}
			}
			a.mu.Unlock()
		}
		ctx, err = a.beginFeedSync(ctx, feed.ID, input.DownloadID)
		if err != nil {
			return err
		}
		defer a.endFeedSync(feed.ID)
		feed.Name = firstName(feed.Name, u.Hostname())
		if feed.Kind == "flyx" {
			sub, _, fetchErr = fetchFLYX(ctx, feed.URL)
			if sub.Meta != nil {
				feed.Meta = sub.Meta
			}
			if fetchErr == nil {
				feed.Name = firstName(sub.Name, feed.Name)
				replaceNodes = true
				bodies, fetchErr = pullFLYXFormats(ctx, u)
			}
		} else {
			var headers http.Header
			bodies.yaml, headers, fetchErr = pullSubscription(ctx, feed.URL, "", maxYAML)
			if meta := withSubscriptionHeaders(nil, headers); meta != nil || fetchErr == nil {
				feed.Meta = meta
			}
			if fetchErr == nil {
				_, params, _ := mime.ParseMediaType(headers.Get("Content-Disposition"))
				feed.Name = firstName(params["filename"], feed.Name)
			}
		}
	default:
		return errors.New("无效的订阅操作")
	}
	if ctx.Err() != nil {
		return ctx.Err()
	}
	var validationErr error
	if bodies.yaml != nil {
		if _, err := readMihomoYAML(bodies.yaml); err != nil {
			bodies.yaml = nil
			validationErr = errors.Join(validationErr, err)
		}
	}
	if bodies.singbox != nil {
		if _, err := readSingboxJSON(bodies.singbox); err != nil {
			bodies.singbox = nil
			validationErr = errors.Join(validationErr, err)
		}
	}
	if bodies.base64 != nil {
		if _, err := parseXraySubscription(bodies.base64, feed.ID); err != nil && (feed.Kind != "flyx" || !validFLYXShareList(bodies.base64)) {
			bodies.base64 = nil
			validationErr = errors.Join(validationErr, fmt.Errorf("Xray 订阅内容无效：%w", err))
		}
	}
	fetchErr = errors.Join(fetchErr, validationErr)
	if err := a.finishFeedDownload(ctx, feed.ID); err != nil {
		return err
	}
	if fetchErr != nil && source != nil {
		// A new node list must not point at files from a different generation.
		// Optional formats that have never worked can still report a warning.
		if !replaceNodes || source.YAML != "" && bodies.yaml == nil ||
			source.Singbox != "" && bodies.singbox == nil || source.Base64 != "" && bodies.base64 == nil {
			return a.recordSyncFailure(*source, now, fetchErr)
		}
	}
	if fetchErr != nil && action != "sync" && !replaceNodes && bodies.yaml == nil && bodies.singbox == nil && bodies.base64 == nil {
		var denied *pullError
		if !errors.As(fetchErr, &denied) || (denied.code != http.StatusForbidden && denied.code != http.StatusUnauthorized) {
			return fetchErr
		}
	}
	feed.AttemptedAt = now
	feed.SyncError = ""
	if fetchErr != nil {
		feed.SyncError = displayError(fetchErr)
	}
	if fetchErr == nil || replaceNodes || bodies.yaml != nil || bodies.singbox != nil || bodies.base64 != nil {
		feed.SyncedAt = time.Now()
	}
	bodies.source = source
	bodies.adding = adding
	err := a.saveFeed(feed, bodies, sub.Nodes, replaceNodes, source != nil)
	if err != nil && source != nil {
		return a.recordSyncFailure(*source, now, err)
	}
	return errors.Join(err, fetchErr)
}

// Only publish the attempt alongside the latest user settings. Going through
// applyConfig here would re-apply system settings and cancel live probes.
func (a *app) recordSyncFailure(source Feed, now time.Time, cause error) error {
	a.opMu.Lock()
	defer a.opMu.Unlock()
	a.mu.Lock()
	next, closing := a.cfg, a.closing
	a.mu.Unlock()
	current, exists := next.feed(source.ID)
	if closing || !exists || !(feedBodies{source: &source}).matches(current) {
		return cause
	}
	if !current.SyncedAt.IsZero() {
		cause = fmt.Errorf("%w，已保留上次成功的订阅", cause)
	}
	current.AttemptedAt, current.SyncError = now, displayError(cause)
	next.Feeds = slices.Clone(next.Feeds)
	next.storeFeed(current)
	if err := writeJSON(a.path, next); err != nil {
		return errors.Join(cause, errors.New("无法保存订阅同步状态"))
	}
	a.mu.Lock()
	a.cfg.Feeds = next.Feeds
	a.feedRevision++
	a.mu.Unlock()
	return cause
}

func firstName(name, fallback string) string {
	if name = strings.TrimSpace(name); name != "" {
		return name
	}
	return fallback
}

// Only an empty, stopped client may select the first online source on its
// own. A manual profile and an inactive subscription are both user choices.
func (a *app) canActivateFirstFeedLocked() bool {
	return a.run == nil && !a.switching && a.cfg.sourceID() == "" && len(a.cfg.Feeds) == 0 && len(a.cfg.Profiles) == 0
}

type newSubscription struct {
	first    bool
	revision uint64
}

type feedBodies struct {
	yaml, singbox, base64 []byte
	// Preserve the source that was actually requested across a long download.
	source  *Feed
	adding  *newSubscription
	offline *offlineApproval
}

func (b feedBodies) matches(current Feed) bool {
	return b.source == nil || b.source.ID == current.ID && b.source.URL == current.URL &&
		b.source.Kind == current.Kind && b.source.SyncedAt.Equal(current.SyncedAt)
}

func pullFLYXFormats(ctx context.Context, u *url.URL) (feedBodies, error) {
	var bodies feedBodies
	formats := []struct {
		format, engine string
		body           *[]byte
	}{{"clash", "Mihomo", &bodies.yaml}, {"singbox", "sing-box", &bodies.singbox}, {"base64", "Xray", &bodies.base64}}
	done := make(chan error, len(formats))
	for _, f := range formats {
		go func() {
			body, _, err := pullSubscription(ctx, flyxURL(u, f.format), f.format, maxYAML)
			*f.body = body
			if err != nil {
				err = fmt.Errorf("%s 配置同步失败：%w", f.engine, err)
			}
			done <- err
		}()
	}
	var err error
	for range formats {
		err = errors.Join(err, <-done)
	}
	return bodies, err
}

func (a *app) saveFeed(feed Feed, bodies feedBodies, nodes []Profile, replaceNodes, requireExisting bool) error {
	a.opMu.Lock()
	defer a.opMu.Unlock()
	cfg, _ := a.routing()
	old, exists := cfg.feed(feed.ID)
	activateNew := cfg.sourceID() == "" && !exists
	if adding := bodies.adding; adding != nil {
		if exists || slices.ContainsFunc(cfg.Feeds, func(saved Feed) bool { return saved.URL == feed.URL }) {
			return errors.New("订阅已变化，请重新同步")
		}
		a.mu.Lock()
		activateNew = adding.first && !feed.SyncedAt.IsZero() && adding.revision == a.revision && a.canActivateFirstFeedLocked()
		a.mu.Unlock()
	}
	if check := bodies.offline; check != nil {
		if check.state != a.offlineState() || check.replace != exists || exists && (old.URL != "" || old.Kind != feed.Kind) {
			return offlineChanged
		}
	}
	if requireExisting && !exists {
		return errors.New("订阅在拉取期间已删除")
	}
	if !bodies.matches(old) {
		return errors.New("订阅已变化，请重新同步")
	}
	if exists {
		feed.AutoSync = old.AutoSync
		feed.UseSubscriptionDNS = old.UseSubscriptionDNS
		feed.ExcludeKeywords = old.ExcludeKeywords
		feed.DisabledFeedRules = old.DisabledFeedRules
		feed.SyncSummary = old.SyncSummary
		feed.SyncNodeChanges = old.SyncNodeChanges
		if feed.SyncedAt.IsZero() {
			feed.SyncedAt = old.SyncedAt
		}
	}
	if !safeProfileID(feed.ID) {
		return errors.New("订阅配置 ID 无效")
	}
	var added, replaced []string
	committed := false
	defer func() {
		remove := added
		if committed {
			remove = replaced
		}
		for _, path := range remove {
			_ = os.Remove(path)
		}
	}()
	for _, file := range []struct {
		body       []byte
		ext        string
		oldVersion string
		version    *string
	}{
		{bodies.yaml, ".yaml", old.YAML, &feed.YAML},
		{bodies.singbox, ".json", old.Singbox, &feed.Singbox},
		{bodies.base64, ".txt", old.Base64, &feed.Base64},
	} {
		*file.version = file.oldVersion
		if file.body == nil {
			continue
		}
		*file.version = feedID("profile:", string(file.body))
		path := a.cachePath(feed.ID, *file.version, file.ext)
		if *file.version == file.oldVersion && profileExists(path) {
			continue
		}
		if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil || writeFile(path, file.body) != nil {
			return errors.New("无法保存订阅配置")
		}
		if *file.version != file.oldVersion {
			added = append(added, path)
			if safeProfileID(file.oldVersion) {
				replaced = append(replaced, a.cachePath(feed.ID, file.oldVersion, file.ext))
			}
		}
	}
	err := a.updateConfig(func(c *Config) error {
		if bodies.offline != nil {
			activateNew = bodies.offline.activate
		}
		if replaceNodes {
			c.replaceHTTPSNodes(feed.ID, nodes)
		}
		c.storeFeed(feed)
		if activateNew {
			c.switchSource(feed.ID)
		}
		if exists && feed.URL != "" && feed.SyncedAt.After(old.SyncedAt) {
			feed.SyncSummary, feed.SyncNodeChanges = a.subscriptionChanges(cfg, *c, feed.ID)
			c.storeFeed(feed)
		}
		return nil
	})
	committed = err == nil
	return err
}

type subscriptionChanges struct {
	Added   []string `json:"added,omitempty"`
	Removed []string `json:"removed,omitempty"`
}

func (a *app) subscriptionChanges(before, after Config, id string) (string, *subscriptionChanges) {
	oldNames := a.subscriptionNodeNames(before, id)
	newNames := a.subscriptionNodeNames(after, id)
	changes := subscriptionChanges{}
	for name := range newNames {
		if !oldNames[name] {
			changes.Added = append(changes.Added, name)
		}
	}
	for name := range oldNames {
		if !newNames[name] {
			changes.Removed = append(changes.Removed, name)
		}
	}
	summary := "节点名单无变化"
	if len(changes.Added)+len(changes.Removed) > 0 {
		slices.Sort(changes.Added)
		slices.Sort(changes.Removed)
		summary = fmt.Sprintf("新增 %d · 移除 %d", len(changes.Added), len(changes.Removed))
	}
	if before.sourceID() == id && after.sourceID() == id && before.Mode != "direct" {
		oldNode, newNode := a.savedSubscriptionNode(before), a.savedSubscriptionNode(after)
		if oldNode != newNode {
			summary += fmt.Sprintf(" · 保存的节点选择：%s → %s", firstName(oldNode, "未选定"), firstName(newNode, "未选定"))
		}
	}
	if len(changes.Added)+len(changes.Removed) == 0 {
		return summary, nil
	}
	return summary, &changes
}

func (a *app) subscriptionNodeNames(cfg Config, id string) map[string]bool {
	feed, ok := cfg.feed(id)
	if !ok {
		return nil
	}
	return a.storedFeedNodes(cfg, feed, nil).names
}

func subscriptionPolicyGroup(proxy mihomoProxy) bool {
	switch strings.ToLower(clashGroupType(proxy.Type)) {
	case "selector", "urltest", "fallback", "loadbalance", "relay":
		return true
	default:
		return len(proxy.All) != 0
	}
}

func (a *app) savedSubscriptionNode(cfg Config) string {
	switch cfg.Engine {
	case "mihomo", "singbox":
		proxies, _ := a.offlineClashProxies(cfg)
		name, _ := trayMainGroup(cfg.Mode, proxies)
		seen := make(map[string]bool)
		for name != "" && !seen[name] {
			seen[name] = true
			group, exists := proxies[name]
			if !exists {
				return ""
			}
			if !subscriptionPolicyGroup(group) {
				return name
			}
			if name != "GLOBAL" && !policySelector(group.Type) {
				return ""
			}
			name = group.Now
		}
		return ""
	case "xray":
		return selectedXrayNode(cfg.XrayActive, a.xrayNodes(cfg)).Name
	default:
		profile, _ := cfg.profile(cfg.Active)
		return profile.Name
	}
}

func profileExists(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.Mode().IsRegular()
}

type feedSync struct {
	downloadID string
	cancel     context.CancelFunc
}

func (a *app) beginFeedSync(ctx context.Context, id, downloadID string) (context.Context, error) {
	a.syncMu.Lock()
	defer a.syncMu.Unlock()
	if a.syncing == nil {
		a.syncing = make(map[string]*feedSync)
	}
	if a.syncing[id] != nil {
		return nil, errors.New("此订阅正在同步")
	}
	if downloadID != "" {
		if !safeProfileID(downloadID) {
			return nil, errors.New("无效的下载标识")
		}
		for _, job := range a.syncing {
			if job.downloadID == downloadID {
				return nil, errors.New("此下载正在进行")
			}
		}
	}
	ctx, cancel := context.WithCancel(ctx)
	a.syncing[id] = &feedSync{downloadID: downloadID, cancel: cancel}
	return ctx, nil
}

// Each UI request has its own handle. A late click cannot stop an automatic
// refresh or the user's next attempt, even for the same feed.
func (a *app) cancelFeedDownload(downloadID string) bool {
	if downloadID == "" {
		return false
	}
	a.syncMu.Lock()
	defer a.syncMu.Unlock()
	for _, job := range a.syncing {
		if job.downloadID == downloadID {
			job.cancel()
			return true
		}
	}
	return false
}

// Once a result is ready to publish, finish the atomic write even if the
// caller navigates away. Until then cancellation leaves no failure notice.
func (a *app) finishFeedDownload(ctx context.Context, id string) error {
	a.syncMu.Lock()
	defer a.syncMu.Unlock()
	a.syncing[id].downloadID = ""
	return ctx.Err()
}

func (a *app) endFeedSync(id string) {
	a.syncMu.Lock()
	defer a.syncMu.Unlock()
	a.syncing[id].cancel()
	delete(a.syncing, id)
}

func (a *app) syncFeeds(ctx context.Context) {
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case now := <-ticker.C:
			a.syncDueFeeds(ctx, now)
		}
	}
}

func (a *app) syncDueFeeds(ctx context.Context, now time.Time) {
	cfg, _ := a.routing()
	for _, f := range cfg.Feeds {
		if ctx.Err() != nil {
			return
		}
		if f.AutoSync && f.URL != "" && now.Sub(f.AttemptedAt) >= f.syncInterval() {
			latest, _ := a.routing()
			current, ok := latest.feed(f.ID)
			if !ok || !current.AutoSync || now.Sub(current.AttemptedAt) < current.syncInterval() {
				continue
			}
			_ = a.importFeed(ctx, "sync", actionInput{ID: f.ID})
		}
	}
}
