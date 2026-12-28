package main

import (
	"archive/zip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

const (
	maxUpdateArchiveBytes   = 300 << 20
	maxUpdateExtractedBytes = 600 << 20
)

type selfUpdateStatus struct {
	Attempt    uint64 `json:"attempt,omitempty"`
	Phase      string `json:"phase"`
	Version    string `json:"version,omitempty"`
	Downloaded int64  `json:"downloaded,omitempty"`
	Total      int64  `json:"total,omitempty"`
	Error      string `json:"error,omitempty"`
	Recheck    bool   `json:"recheck,omitempty"`
}

type updateSelection struct {
	Version string `json:"version"`
	SHA256  string `json:"sha256"`
	Size    int64  `json:"size"`
}

type selfUpdateJob struct {
	ctx      context.Context
	cancel   context.CancelFunc
	done     chan struct{}
	attempt  uint64
	expected updateSelection
}

var errChangedPackage = errors.New("可用版本或安装包已变化，请重新检查更新")

func validPackageDigest(digest string) bool {
	if len(digest) != sha256.Size*2 {
		return false
	}
	_, err := hex.DecodeString(digest)
	return err == nil
}

func (asset manifestAsset) problem() string {
	switch {
	case asset.URL == "":
		return "未找到匹配当前系统和架构的更新包，请查看发布页"
	case !allowedUpdateURL(asset.URL):
		return "已拦截不受信任的更新地址，请查看发布页"
	case !validPackageDigest(asset.SHA256):
		return "未提供有效的 SHA-256 校验值，请查看发布页"
	case asset.Size < 0 || asset.Size > maxUpdateArchiveBytes:
		return "安装包大小异常，无法自动更新"
	}
	return ""
}

func desktopAssetKey() string {
	key := runtime.GOOS + "-" + runtime.GOARCH
	if appVariant == "https-only" {
		key += "-https-only"
	}
	return key
}

func fetchClientManifest(ctx context.Context, client *http.Client) (updateManifest, bool) {
	if !allowedUpdateURL(updateManifestURL) || ctx.Err() != nil {
		return updateManifest{}, false
	}
	ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	var manifest updateManifest
	if failure := fetchReleaseJSON(ctx, client, updateManifestURL, &manifest); failure != "" {
		return updateManifest{}, false
	}
	if manifest.Desktop == nil || parseReleaseVersion(manifest.Desktop.Version) == nil {
		return updateManifest{}, false
	}
	manifest.Desktop.Version = strings.TrimSpace(manifest.Desktop.Version)
	return manifest, true
}

func allowedUpdateURL(raw string) bool {
	u, err := url.Parse(raw)
	if err != nil || u.Hostname() == "" || u.User != nil || u.Fragment != "" || strings.Contains(raw, "#") {
		return false
	}
	host := strings.ToLower(u.Hostname())
	if u.Scheme == "https" && (u.Port() == "" || u.Port() == "443") &&
		(host == "github.com" || strings.HasSuffix(host, ".githubusercontent.com") || host == "githubusercontent.com") {
		return true
	}
	manifest, err := url.Parse(updateManifestURL)
	if err != nil || manifest.User != nil || u.Scheme != manifest.Scheme || !strings.EqualFold(manifest.Host, u.Host) {
		return false
	}
	// Tests use HTTP only on the exact loopback origin serving the manifest.
	return u.Scheme == "https" || (u.Scheme == "http" && (host == "127.0.0.1" || host == "localhost" || host == "::1"))
}

func (a *app) selfUpdateSnapshot() selfUpdateStatus {
	a.updateMu.Lock()
	defer a.updateMu.Unlock()
	if a.updateState.Phase == "" {
		return selfUpdateStatus{Phase: "idle"}
	}
	return a.updateState
}

func (a *app) startSelfUpdate(expected updateSelection, quit func()) error {
	if !selfUpdateSupported() {
		return errors.New("当前平台暂不支持应用内自动更新，请前往发布页手动下载")
	}
	if compareVersion(appVersion, expected.Version) >= 0 || !validPackageDigest(expected.SHA256) ||
		expected.Size < 0 || expected.Size > maxUpdateArchiveBytes {
		return errors.New("更新信息无效，请重新检查")
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.closing {
		return errors.New("应用正在退出")
	}
	a.updateMu.Lock()
	defer a.updateMu.Unlock()
	if a.updateJob != nil || a.updateState.Phase == "restarting" {
		return errors.New("更新正在进行中")
	}
	ctx, cancel := context.WithCancel(context.Background())
	job := &selfUpdateJob{ctx: ctx, cancel: cancel, done: make(chan struct{}),
		attempt: a.updateState.Attempt + 1, expected: expected}
	a.updateJob = job
	a.updateState = selfUpdateStatus{Attempt: job.attempt, Phase: "preparing", Version: expected.Version, Total: expected.Size}
	go a.runSelfUpdate(job, quit)
	return nil
}

// Cancellation and entry into the installer are serialized by the same mutex.
func (a *app) updatePhase(job *selfUpdateJob, phase string, downloaded, total int64) error {
	a.updateMu.Lock()
	defer a.updateMu.Unlock()
	if a.updateJob != job || job.ctx.Err() != nil {
		return context.Canceled
	}
	a.updateState = selfUpdateStatus{Attempt: job.attempt, Version: job.expected.Version, Phase: phase,
		Downloaded: downloaded, Total: total}
	return nil
}

func (a *app) cancelSelfUpdate(attempt uint64) error {
	a.updateMu.Lock()
	defer a.updateMu.Unlock()
	if a.updateJob == nil || attempt != a.updateJob.attempt {
		return errors.New("更新任务已结束或已切换，请刷新进度")
	}
	if a.updateState.Phase == "installing" {
		return errors.New("已开始安装，无法取消")
	}
	a.updateState.Phase = "cancelling"
	a.updateJob.cancel()
	return nil
}

func (a *app) stopSelfUpdate() {
	a.updateMu.Lock()
	job := a.updateJob
	a.updateMu.Unlock()
	if job != nil {
		_ = a.cancelSelfUpdate(job.attempt)
		<-job.done
	}
}

func updateHTTPClient(port int, timeout time.Duration) *http.Client {
	transport := &http.Transport{
		ResponseHeaderTimeout:  15 * time.Second,
		MaxResponseHeaderBytes: siteProbeBody,
		DisableCompression:     true,
	}
	if port > 0 {
		transport.Proxy = http.ProxyURL(testProxyURL(port))
	}
	return &http.Client{
		Timeout:   timeout,
		Transport: transport,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= 6 {
				return errors.New("更新下载重定向次数过多")
			}
			if !allowedUpdateURL(req.URL.String()) {
				return errors.New("更新重定向目标不受信任")
			}
			req.Header.Del("Referer")
			return nil
		},
	}
}

func (a *app) updateHTTPClients() []*http.Client {
	a.mu.Lock()
	port := 0
	if a.run != nil {
		port = a.cfg.HTTPPort
	}
	a.mu.Unlock()

	var clients []*http.Client
	if port > 0 {
		clients = append(clients, updateHTTPClient(port, 10*time.Minute))
	}
	clients = append(clients, updateHTTPClient(0, 10*time.Minute))
	return clients
}

func (a *app) runSelfUpdate(job *selfUpdateJob, quit func()) {
	err := a.prepareSelfUpdate(job)
	a.updateMu.Lock()
	state := a.updateState
	switch {
	case job.ctx.Err() != nil:
		state.Phase = "cancelled"
	case err != nil:
		state.Phase = "error"
		state.Error = redactDetail(err.Error())
		state.Recheck = errors.Is(err, errChangedPackage)
	default:
		state.Phase = "restarting"
	}
	job.cancel()
	a.updateState = state
	a.updateJob = nil
	close(job.done)
	a.updateMu.Unlock()

	switch state.Phase {
	case "error":
		a.logs.add("ERROR", "", "自动更新失败: "+state.Error)
	case "restarting":
		a.logs.add("INFO", "", fmt.Sprintf("FlyxMesh %s 校验通过，正在重启完成更新", state.Version))
		time.Sleep(350 * time.Millisecond)
		if quit != nil {
			quit()
		}
	}
}

func (a *app) prepareSelfUpdate(job *selfUpdateJob) error {
	clients := a.updateHTTPClients()
	defer func() {
		for _, client := range clients {
			client.CloseIdleConnections()
		}
	}()
	var manifest updateManifest
	for _, client := range clients {
		if err := job.ctx.Err(); err != nil {
			return err
		}
		if value, ok := fetchClientManifest(job.ctx, client); ok {
			manifest = value
			break
		}
	}
	if manifest.Desktop == nil {
		return errors.New("无法获取更新清单，请稍后重试或前往发布页下载")
	}
	asset := manifest.Desktop.Assets[desktopAssetKey()]
	expected := job.expected
	if manifest.Desktop.Version != expected.Version || !strings.EqualFold(asset.SHA256, expected.SHA256) ||
		asset.Size != expected.Size || asset.problem() != "" {
		return errChangedPackage
	}

	stageDir, err := os.MkdirTemp("", "flyxmesh-update-*")
	if err != nil {
		return errors.New("无法创建临时更新目录")
	}
	keepStage := false
	defer func() {
		if !keepStage {
			_ = os.RemoveAll(stageDir)
		}
	}()

	archivePath := filepath.Join(stageDir, "update.zip")
	a.logs.add("INFO", "", fmt.Sprintf("开始下载 FlyxMesh %s 更新包", expected.Version))
	var actualSHA string
	var size int64
	for _, client := range clients {
		if err := a.updatePhase(job, "downloading", 0, asset.Size); err != nil {
			return err
		}
		actualSHA, size, err = downloadArchive(job.ctx, client, asset.URL, archivePath, asset.Size, func(downloaded, total int64) {
			_ = a.updatePhase(job, "downloading", downloaded, total)
		})
		if err == nil || job.ctx.Err() != nil || errors.Is(err, errChangedPackage) {
			break
		}
	}
	if err != nil {
		return err
	}
	if err := a.updatePhase(job, "verifying", size, size); err != nil {
		return err
	}
	if !strings.EqualFold(actualSHA, expected.SHA256) {
		return errors.New("更新包 SHA-256 校验不匹配，已中止安装")
	}

	extractDir := filepath.Join(stageDir, "extracted")
	if err := a.updatePhase(job, "extracting", size, size); err != nil {
		return err
	}
	if err := extractUpdateArchive(job.ctx, archivePath, extractDir); err != nil {
		return errors.New("无法解压更新包，请确认剩余空间或重新下载")
	}

	if err := a.updatePhase(job, "staging", size, size); err != nil {
		return err
	}
	if err := validateDesktopPayload(job.ctx, extractDir, runtime.GOOS, runtime.GOARCH, appVariant); err != nil {
		return err
	}
	exe := a.platform.exe
	if exe == "" {
		exe, _ = os.Executable()
	}
	work, err := prepareUpdateSwap(job.ctx, extractDir, exe, expected.Version)
	if err != nil {
		return err
	}
	defer func() {
		if !keepStage {
			_ = os.RemoveAll(work)
		}
	}()
	if err := a.updatePhase(job, "installing", size, size); err != nil {
		return err
	}
	forget := a.rememberUpdate(expected.Version)
	if err := installStagedUpdate(stageDir, work, exe); err != nil {
		forget()
		return err
	}
	keepStage = true
	return nil
}

func downloadArchive(ctx context.Context, client *http.Client, targetURL, destPath string, expectedSize int64, progress func(int64, int64)) (string, int64, error) {
	if !allowedUpdateURL(targetURL) || expectedSize < 0 || expectedSize > maxUpdateArchiveBytes {
		return "", 0, errChangedPackage
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, targetURL, nil)
	if err != nil {
		return "", 0, errors.New("无法创建下载请求")
	}
	req.Header.Set("User-Agent", appName)
	req.Header.Set("Accept-Encoding", "identity")
	resp, err := client.Do(req)
	if err != nil {
		return "", 0, errors.New("下载更新包失败，请检查网络连接")
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", 0, fmt.Errorf("下载更新包返回 HTTP %d", resp.StatusCode)
	}
	total := resp.ContentLength
	if total == 0 || total > maxUpdateArchiveBytes || (total > 0 && expectedSize > 0 && total != expectedSize) {
		return "", 0, errChangedPackage
	}
	if total < 0 {
		total = expectedSize
	}
	if progress != nil {
		progress(0, total)
	}

	file, err := os.OpenFile(destPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0600)
	if err != nil {
		return "", 0, errors.New("无法写入临时更新文件")
	}
	defer file.Close()
	hasher := sha256.New()
	limited := io.LimitReader(resp.Body, maxUpdateArchiveBytes+1)
	buf := make([]byte, 64<<10)
	var downloaded int64
	lastReport := time.Now()
	for {
		if err := ctx.Err(); err != nil {
			return "", 0, err
		}
		n, readErr := limited.Read(buf)
		if n > 0 {
			downloaded += int64(n)
			if downloaded > maxUpdateArchiveBytes || (total > 0 && downloaded > total) {
				return "", 0, errChangedPackage
			}
			if _, err := file.Write(buf[:n]); err != nil {
				return "", 0, errors.New("写入更新包失败，请检查剩余空间")
			}
			_, _ = hasher.Write(buf[:n])
			if progress != nil && time.Since(lastReport) >= 120*time.Millisecond {
				progress(downloaded, total)
				lastReport = time.Now()
			}
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			return "", 0, errors.New("下载更新包中断")
		}
	}
	if downloaded == 0 || (total > 0 && downloaded != total) {
		return "", 0, errors.New("安装包下载不完整，请重试")
	}
	if err := file.Sync(); err != nil {
		return "", 0, errors.New("保存更新包失败")
	}
	return hex.EncodeToString(hasher.Sum(nil)), downloaded, nil
}

type updateReader struct {
	ctx context.Context
	src io.Reader
}

func (r updateReader) Read(p []byte) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.src.Read(p)
}

func extractUpdateArchive(ctx context.Context, archivePath, destDir string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	reader, err := zip.OpenReader(archivePath)
	if err != nil {
		return err
	}
	defer reader.Close()

	cleanRoot := filepath.Clean(destDir)
	if err := os.MkdirAll(cleanRoot, 0700); err != nil {
		return err
	}
	var totalBytes int64
	if len(reader.File) == 0 || len(reader.File) > 10000 {
		return errors.New("更新包文件数量异常")
	}
	for _, entry := range reader.File {
		if err := ctx.Err(); err != nil {
			return err
		}
		if !filepath.IsLocal(entry.Name) || strings.Contains(entry.Name, "\\") ||
			entry.UncompressedSize64 > uint64(maxUpdateExtractedBytes-totalBytes) {
			return errors.New("更新包包含非法路径或文件过大")
		}
		if entry.Mode()&os.ModeSymlink != 0 {
			return errors.New("更新包包含不允许的符号链接")
		}
		target := filepath.Join(cleanRoot, filepath.FromSlash(entry.Name))
		rel, err := filepath.Rel(cleanRoot, target)
		if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
			return errors.New("更新包包含非法路径")
		}
		if entry.FileInfo().IsDir() {
			if err := os.MkdirAll(target, 0755); err != nil {
				return err
			}
			continue
		}
		if err := os.MkdirAll(filepath.Dir(target), 0755); err != nil {
			return err
		}
		src, err := entry.Open()
		if err != nil {
			return err
		}
		perm := entry.Mode().Perm()
		if perm == 0 {
			perm = 0644
		}
		dst, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_EXCL, perm)
		if err != nil {
			src.Close()
			return err
		}
		n, copyErr := io.Copy(dst, io.LimitReader(updateReader{ctx: ctx, src: src}, maxUpdateExtractedBytes-totalBytes+1))
		closeErr := dst.Close()
		src.Close()
		if copyErr != nil {
			return copyErr
		}
		if closeErr != nil {
			return closeErr
		}
		totalBytes += n
		if totalBytes > maxUpdateExtractedBytes {
			return errors.New("更新包解压后超出安全大小限制")
		}
	}
	return nil
}
