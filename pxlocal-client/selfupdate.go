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
	Phase      string `json:"phase"`
	Version    string `json:"version,omitempty"`
	Downloaded int64  `json:"downloaded,omitempty"`
	Total      int64  `json:"total,omitempty"`
	Error      string `json:"error,omitempty"`
}

func desktopAssetKey() string {
	key := runtime.GOOS + "-" + runtime.GOARCH
	if appVariant == "https-only" {
		key += "-https-only"
	}
	return key
}

func fetchClientManifest(ctx context.Context, client *http.Client) (updateManifest, bool) {
	if strings.TrimSpace(updateManifestURL) == "" {
		return updateManifest{}, false
	}
	ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	var manifest updateManifest
	if failure := fetchReleaseJSON(ctx, client, updateManifestURL, &manifest); failure != "" {
		return updateManifest{}, false
	}
	if manifest.Desktop == nil || manifest.Desktop.Version == "" {
		return updateManifest{}, false
	}
	return manifest, true
}

func allowedUpdateURL(raw string) bool {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Hostname() == "" || u.User != nil {
		return false
	}
	host := strings.ToLower(u.Hostname())
	if u.Scheme == "https" {
		if host == "github.com" || strings.HasSuffix(host, ".githubusercontent.com") || host == "githubusercontent.com" {
			return true
		}
		if manifest, err := url.Parse(updateManifestURL); err == nil && strings.EqualFold(manifest.Hostname(), host) {
			return true
		}
		return false
	}
	// Permit HTTP only when pointed at the exact same loopback host as updateManifestURL (for tests).
	if u.Scheme == "http" && (host == "127.0.0.1" || host == "localhost") {
		if manifest, err := url.Parse(updateManifestURL); err == nil && strings.EqualFold(manifest.Hostname(), host) {
			return true
		}
	}
	return false
}

func (a *app) selfUpdateSnapshot() selfUpdateStatus {
	a.updateMu.Lock()
	defer a.updateMu.Unlock()
	if a.updateState.Phase == "" {
		return selfUpdateStatus{Phase: "idle"}
	}
	return a.updateState
}

func (a *app) setSelfUpdate(state selfUpdateStatus) {
	a.updateMu.Lock()
	a.updateState = state
	a.updateMu.Unlock()
}

func (a *app) startSelfUpdate(quit func()) error {
	if !selfUpdateSupported() {
		return errors.New("当前平台暂不支持应用内自动更新，请前往发布页手动下载")
	}
	a.updateMu.Lock()
	switch a.updateState.Phase {
	case "downloading", "verifying", "extracting", "installing", "restarting":
		a.updateMu.Unlock()
		return errors.New("更新正在进行中")
	}
	a.updateState = selfUpdateStatus{Phase: "downloading"}
	a.updateMu.Unlock()

	go a.runSelfUpdate(quit)
	return nil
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

func (a *app) runSelfUpdate(quit func()) {
	fail := func(version, message string) {
		a.logs.add("ERROR", "", "自动更新失败: "+message)
		a.setSelfUpdate(selfUpdateStatus{Phase: "error", Version: version, Error: message})
	}
	clients := a.updateHTTPClients()
	defer func() {
		for _, c := range clients {
			c.CloseIdleConnections()
		}
	}()

	var (
		manifest updateManifest
		ok       bool
	)
	for _, client := range clients {
		manifest, ok = fetchClientManifest(context.Background(), client)
		if ok {
			break
		}
	}
	if !ok || manifest.Desktop == nil {
		fail("", "无法获取更新清单，请稍后重试或前往发布页下载")
		return
	}
	version := manifest.Desktop.Version
	if compareVersion(appVersion, version) >= 0 {
		fail(version, "当前已是最新版本")
		return
	}
	asset, exists := manifest.Desktop.Assets[desktopAssetKey()]
	if !exists || asset.URL == "" || len(asset.SHA256) != 64 {
		fail(version, "未找到匹配当前系统架构的更新包")
		return
	}
	if !allowedUpdateURL(asset.URL) {
		fail(version, "更新包下载地址不受信任")
		return
	}

	stageDir, err := os.MkdirTemp("", "flyxmesh-update-*")
	if err != nil {
		fail(version, "无法创建临时更新目录")
		return
	}
	keepStage := false
	defer func() {
		if !keepStage {
			_ = os.RemoveAll(stageDir)
		}
	}()

	archivePath := filepath.Join(stageDir, "update.zip")
	a.setSelfUpdate(selfUpdateStatus{Phase: "downloading", Version: version, Total: asset.Size})
	a.logs.add("INFO", "", fmt.Sprintf("开始下载 FlyxMesh %s 更新包", version))

	var (
		actualSHA string
		dlErr     error
	)
	for _, client := range clients {
		actualSHA, dlErr = a.downloadUpdateArchive(client, asset.URL, archivePath, version, asset.Size)
		if dlErr == nil {
			break
		}
	}
	if dlErr != nil {
		fail(version, dlErr.Error())
		return
	}

	a.setSelfUpdate(selfUpdateStatus{Phase: "verifying", Version: version, Downloaded: asset.Size, Total: asset.Size})
	if !strings.EqualFold(actualSHA, asset.SHA256) {
		fail(version, "更新包 SHA-256 校验不匹配，已中止安装")
		return
	}

	extractDir := filepath.Join(stageDir, "extracted")
	a.setSelfUpdate(selfUpdateStatus{Phase: "extracting", Version: version, Downloaded: asset.Size, Total: asset.Size})
	if err := extractZipSafe(archivePath, extractDir); err != nil {
		fail(version, "解压更新包失败: "+err.Error())
		return
	}

	a.setSelfUpdate(selfUpdateStatus{Phase: "installing", Version: version, Downloaded: asset.Size, Total: asset.Size})
	exe := a.platform.exe
	if exe == "" {
		exe, _ = os.Executable()
	}
	if err := installStagedUpdate(stageDir, extractDir, exe); err != nil {
		fail(version, err.Error())
		return
	}
	keepStage = true
	a.logs.add("INFO", "", fmt.Sprintf("FlyxMesh %s 校验通过，正在重启完成更新", version))
	a.setSelfUpdate(selfUpdateStatus{Phase: "restarting", Version: version, Downloaded: asset.Size, Total: asset.Size})
	time.Sleep(350 * time.Millisecond)
	if quit != nil {
		quit()
	}
}

func (a *app) downloadUpdateArchive(client *http.Client, targetURL, destPath, version string, expectedSize int64) (string, error) {
	req, err := http.NewRequest(http.MethodGet, targetURL, nil)
	if err != nil {
		return "", errors.New("无法创建下载请求")
	}
	req.Header.Set("User-Agent", appName)
	resp, err := client.Do(req)
	if err != nil {
		return "", errors.New("下载更新包失败，请检查网络连接")
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("下载更新包返回 HTTP %d", resp.StatusCode)
	}
	total := resp.ContentLength
	if total <= 0 {
		total = expectedSize
	}
	if total > maxUpdateArchiveBytes {
		return "", errors.New("更新包大小超出安全限制")
	}

	file, err := os.OpenFile(destPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0600)
	if err != nil {
		return "", errors.New("无法写入临时更新文件")
	}
	defer file.Close()

	hasher := sha256.New()
	limited := io.LimitReader(resp.Body, maxUpdateArchiveBytes+1)
	buf := make([]byte, 64<<10)
	var downloaded int64
	lastReport := time.Now()
	for {
		n, readErr := limited.Read(buf)
		if n > 0 {
			downloaded += int64(n)
			if downloaded > maxUpdateArchiveBytes {
				return "", errors.New("更新包大小超出安全限制")
			}
			if _, err := file.Write(buf[:n]); err != nil {
				return "", errors.New("写入更新包失败")
			}
			_, _ = hasher.Write(buf[:n])
			if time.Since(lastReport) >= 120*time.Millisecond {
				a.setSelfUpdate(selfUpdateStatus{Phase: "downloading", Version: version, Downloaded: downloaded, Total: total})
				lastReport = time.Now()
			}
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			return "", errors.New("下载更新包中断")
		}
	}
	if err := file.Sync(); err != nil {
		return "", errors.New("保存更新包失败")
	}
	a.setSelfUpdate(selfUpdateStatus{Phase: "downloading", Version: version, Downloaded: downloaded, Total: total})
	return hex.EncodeToString(hasher.Sum(nil)), nil
}

func extractZipSafe(archivePath, destDir string) error {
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
	for _, entry := range reader.File {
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
		dst, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, perm)
		if err != nil {
			src.Close()
			return err
		}
		n, copyErr := io.Copy(dst, io.LimitReader(src, maxUpdateExtractedBytes-totalBytes+1))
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
