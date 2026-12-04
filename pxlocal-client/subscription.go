package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"math"
	"mime"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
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
	u, err := url.Parse(strings.TrimSpace(link))
	if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Hostname() == "" || u.User != nil {
		return nil, errors.New("请填写有效的 HTTP(S) 订阅链接")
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
	agent := "FLYXMESH/1 Mihomo"
	if format == "clash" {
		req.Header.Set("X-Flyxmesh-Subscription", "1")
	}
	if format == "pxlocal" {
		agent = "PxLocal/1"
	}
	req.Header.Set("User-Agent", agent)
	res, err := client.Do(req)
	if err != nil {
		return nil, nil, errors.New("无法拉取订阅，请检查网络和订阅地址")
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		reason := fmt.Sprintf("订阅拉取失败（HTTP %d）", res.StatusCode)
		if res.StatusCode == http.StatusForbidden && format != "" {
			body, _ := io.ReadAll(io.LimitReader(res.Body, 512))
			msg := strings.TrimSpace(string(body))
			if strings.HasPrefix(msg, "⚠️ ") && !strings.ContainsFunc(msg, unicode.IsControl) {
				reason = msg
			}
		}
		return nil, res.Header, &pullError{res.StatusCode, reason}
	}
	body, err := io.ReadAll(io.LimitReader(res.Body, limit+1))
	if err != nil || int64(len(body)) > limit {
		return nil, res.Header, errors.New("无法读取订阅或订阅文件过大")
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
	var sub subscription
	var yamlBody []byte
	var fetchErr error
	var replaceNodes bool
	now := time.Now()

	switch action {
	case "import-flyx", "import-mihomo":
		if len(input.Texts) != 1 {
			return errors.New("请选择文件或粘贴一份订阅配置")
		}
		if action == "import-flyx" {
			var err error
			sub, err = parseSubscription(strings.NewReader(input.Texts[0]))
			if err != nil {
				return err
			}
			feed.Name = strings.TrimSpace(sub.Name)
			if feed.Name == "" {
				feed.Name = "FLYX"
			}
			feed.ID, feed.Kind, feed.Meta = feedID("json:", feed.Name), "flyx", sub.Meta
			replaceNodes = true
		} else {
			feed.Name = strings.TrimSpace(input.Name)
			if feed.Name == "" {
				feed.Name = "离线 Mihomo 配置"
			}
			feed.ID, feed.Kind = feedID("yaml:", feed.Name), "mihomo"
			yamlBody = []byte(input.Texts[0])
		}
	case "subscribe", "sync":
		if action == "sync" {
			cfg, _ := a.routing()
			var exists bool
			feed, exists = cfg.feed(input.ID)
			if !exists || feed.URL == "" {
				return errors.New("此订阅没有在线同步链接")
			}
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
		if !a.beginFeedSync(feed.ID) {
			return errors.New("此订阅正在同步")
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
				yamlBody, _, fetchErr = pullSubscription(ctx, flyxURL(u, "clash"), "clash", maxYAML)
			}
		} else {
			var headers http.Header
			yamlBody, headers, fetchErr = pullSubscription(ctx, feed.URL, "", maxYAML)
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
	if fetchErr == nil && yamlBody != nil {
		_, fetchErr = readMihomoYAML(yamlBody)
		if fetchErr != nil {
			yamlBody = nil
		}
	}
	if fetchErr != nil && replaceNodes {
		fetchErr = fmt.Errorf("Mihomo 配置同步失败：%w", fetchErr)
	}
	if fetchErr != nil && action != "sync" && (!replaceNodes || len(sub.Nodes) == 0) {
		var denied *pullError
		if !errors.As(fetchErr, &denied) || (denied.code != http.StatusForbidden && denied.code != http.StatusUnauthorized) {
			return fetchErr
		}
	}
	feed.AttemptedAt = now
	feed.SyncError = ""
	if fetchErr != nil {
		feed.SyncError = fetchErr.Error()
	}
	if fetchErr == nil || replaceNodes && len(sub.Nodes) > 0 {
		feed.SyncedAt = time.Now()
	}
	err := a.saveFeed(feed, yamlBody, sub.Nodes, replaceNodes, action == "sync")
	if err != nil && action == "sync" {
		_ = a.update(func(c *Config) error {
			if current, exists := c.feed(feed.ID); exists {
				current.AttemptedAt, current.SyncError = now, err.Error()
				c.storeFeed(current)
			}
			return nil
		})
	}
	return errors.Join(err, fetchErr)
}

func firstName(name, fallback string) string {
	if name = strings.TrimSpace(name); name != "" {
		return name
	}
	return fallback
}

func (a *app) saveFeed(feed Feed, body []byte, nodes []Profile, replaceNodes, requireExisting bool) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	old, exists := a.cfg.feed(feed.ID)
	if requireExisting && !exists {
		return errors.New("订阅在拉取期间已删除")
	}
	if exists {
		feed.AutoSync, feed.YAML = old.AutoSync, old.YAML
		if feed.SyncedAt.IsZero() {
			feed.SyncedAt = old.SyncedAt
		}
	}
	newPath := ""
	if body != nil {
		if !safeProfileID(feed.ID) {
			return errors.New("订阅配置 ID 无效")
		}
		feed.YAML = feedID("profile:", string(body))
		if feed.YAML != old.YAML || !profileExists(a.profilePath(feed)) {
			newPath = a.profilePath(feed)
			if err := os.MkdirAll(filepath.Dir(newPath), 0700); err != nil || writeFile(newPath, body) != nil {
				return errors.New("无法保存 Mihomo 订阅配置")
			}
		}
	}
	err := a.updateLocked(func(c *Config) error {
		if replaceNodes {
			c.replaceHTTPSNodes(feed.ID, nodes)
		}
		c.storeFeed(feed)
		return nil
	})
	if err != nil && newPath != "" {
		_ = os.Remove(newPath)
	}
	if err == nil && newPath != "" && safeProfileID(old.YAML) && old.YAML != feed.YAML {
		_ = os.Remove(a.profilePath(old))
	}
	return err
}

func profileExists(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.Mode().IsRegular()
}

func (a *app) beginFeedSync(id string) bool {
	a.syncMu.Lock()
	defer a.syncMu.Unlock()
	if a.syncing == nil {
		a.syncing = make(map[string]bool)
	}
	if a.syncing[id] {
		return false
	}
	a.syncing[id] = true
	return true
}

func (a *app) endFeedSync(id string) {
	a.syncMu.Lock()
	defer a.syncMu.Unlock()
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
			_ = a.importFeed(ctx, "sync", actionInput{ID: f.ID})
		}
	}
}
