package main

import (
	"cmp"
	"context"
	"fmt"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"time"
)

// Release builds can point update checks at the repository that published them.
var (
	releaseRepository = "iabap/flyxmesh"
	updateManifestURL = "https://github.com/" + releaseRepository + "/releases/download/updates-manifest/updates.json"
)

var updateEndpoints = map[string]string{
	"flyxmesh": "https://api.github.com/repos/" + releaseRepository + "/releases",
	"mihomo":   "https://api.github.com/repos/MetaCubeX/mihomo/releases/latest",
	"singbox":  "https://api.github.com/repos/SagerNet/sing-box/releases/latest",
	"xray":     "https://api.github.com/repos/XTLS/Xray-core/releases/latest",
}

func releasePage(id string) string {
	switch id {
	case "flyxmesh":
		return "https://github.com/" + releaseRepository + "/releases"
	case "mihomo":
		return "https://github.com/MetaCubeX/mihomo/releases"
	case "singbox":
		return "https://github.com/SagerNet/sing-box/releases"
	case "xray":
		return "https://github.com/XTLS/Xray-core/releases"
	}
	return ""
}

type updateItem struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Current     string `json:"current"`
	Latest      string `json:"latest,omitempty"`
	HasUpdate   bool   `json:"has_update"`
	URL         string `json:"url"`
	Notes       string `json:"notes,omitempty"`
	DownloadURL string `json:"download_url,omitempty"`
	SHA256      string `json:"sha256,omitempty"`
	Size        int64  `json:"size,omitempty"`
	CanInstall  bool   `json:"can_install,omitempty"`
	Error       string `json:"error,omitempty"`
}

type manifestAsset struct {
	Name   string `json:"name"`
	URL    string `json:"url"`
	SHA256 string `json:"sha256"`
	Size   int64  `json:"size"`
}

type manifestPlatform struct {
	Version    string                   `json:"version"`
	Tag        string                   `json:"tag"`
	ReleaseURL string                   `json:"release_url"`
	Notes      string                   `json:"notes"`
	Assets     map[string]manifestAsset `json:"assets"`
}

type updateManifest struct {
	Schema      int               `json:"schema"`
	GeneratedAt string            `json:"generated_at"`
	Desktop     *manifestPlatform `json:"desktop,omitempty"`
}

func (m updateManifest) fresh(now time.Time) bool {
	generated, err := time.Parse(time.RFC3339, m.GeneratedAt)
	return err == nil && !generated.After(now) && now.Sub(generated) < 24*time.Hour
}

type updateCheckResponse struct {
	CheckedAt time.Time    `json:"checked_at"`
	Items     []updateItem `json:"items"`
}

var (
	releaseVersionPattern = regexp.MustCompile(`^[vV]?([0-9]+)\.([0-9]+)\.([0-9]+)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$`)
	compactPrerelease     = regexp.MustCompile(`^(alpha|beta|rc)([0-9]+)(\.|$)`)
)

// compareVersion returns a negative result when latest is newer. Missing,
// development and unrecognized versions cannot establish an upgrade.
func compareVersion(current, latest string) int {
	left := releaseVersionPattern.FindStringSubmatch(strings.TrimSpace(current))
	right := releaseVersionPattern.FindStringSubmatch(strings.TrimSpace(latest))
	if left == nil || right == nil {
		return 0
	}
	for i := 1; i <= 3; i++ {
		if order := compareVersionNumber(left[i], right[i]); order != 0 {
			return order
		}
	}

	if left[4] == "" || right[4] == "" {
		if left[4] == right[4] {
			return 0
		}
		if left[4] == "" {
			return 1
		}
		return -1
	}
	a := strings.Split(compactPrerelease.ReplaceAllString(left[4], "${1}.${2}${3}"), ".")
	b := strings.Split(compactPrerelease.ReplaceAllString(right[4], "${1}.${2}${3}"), ".")
	for i := 0; i < min(len(a), len(b)); i++ {
		numericA := strings.Trim(a[i], "0123456789") == ""
		numericB := strings.Trim(b[i], "0123456789") == ""
		switch {
		case numericA && numericB:
			if order := compareVersionNumber(a[i], b[i]); order != 0 {
				return order
			}
		case numericA:
			return -1
		case numericB:
			return 1
		default:
			if order := strings.Compare(a[i], b[i]); order != 0 {
				return order
			}
		}
	}
	return cmp.Compare(len(a), len(b))
}

func compareVersionNumber(a, b string) int {
	a, b = strings.TrimLeft(a, "0"), strings.TrimLeft(b, "0")
	if order := cmp.Compare(len(a), len(b)); order != 0 {
		return order
	}
	return strings.Compare(a, b)
}

func (a *app) checkUpdates(ctx context.Context) updateCheckResponse {
	a.mu.Lock()
	port := 0
	if a.run != nil {
		port = a.cfg.HTTPPort
	}
	a.mu.Unlock()

	client := siteProbeClient(port)
	if port == 0 {
		client.Transport.(*http.Transport).Proxy = nil
	}
	defer client.CloseIdleConnections()
	manifestClient := updateHTTPClient(port, 8*time.Second)
	defer manifestClient.CloseIdleConnections()
	items := []updateItem{
		{ID: "flyxmesh", Name: appName},
		{ID: "mihomo", Name: engineName("mihomo")},
		{ID: "singbox", Name: engineName("singbox")},
		{ID: "xray", Name: engineName("xray")},
	}
	var work sync.WaitGroup
	for i := range items {
		work.Go(func() {
			item := &items[i]
			item.URL = releasePage(item.ID)
			if item.ID == "flyxmesh" {
				manifest, ok := fetchClientManifest(ctx, manifestClient)
				if !ok && port > 0 {
					direct := updateHTTPClient(0, 8*time.Second)
					defer direct.CloseIdleConnections()
					manifest, ok = fetchClientManifest(ctx, direct)
				}
				if !ok || manifest.Desktop == nil || !releaseVersionPattern.MatchString(manifest.Desktop.Version) {
					item.Latest, item.Error = fetchLatestClientRelease(ctx, client, updateEndpoints[item.ID])
					return
				}
				if !manifest.fresh(time.Now()) {
					latest, failure := fetchLatestClientRelease(ctx, client, updateEndpoints[item.ID])
					if failure == "" && compareVersion(manifest.Desktop.Version, latest) < 0 {
						// Never offer the old package or checksum for a newer tag.
						item.Latest = latest
						return
					}
				}
				item.Latest = manifest.Desktop.Version
				item.Notes = manifest.Desktop.Notes
				if manifest.Desktop.ReleaseURL != "" {
					item.URL = manifest.Desktop.ReleaseURL
				}
				if asset, ok := manifest.Desktop.Assets[desktopAssetKey()]; ok {
					item.DownloadURL = asset.URL
					item.SHA256 = asset.SHA256
					item.Size = asset.Size
				}
			} else {
				item.Latest, item.Error = fetchLatestRelease(ctx, client, updateEndpoints[item.ID])
			}
		})
	}
	versions := a.coreVersions(ctx)
	work.Wait()
	for i := range items {
		item := &items[i]
		item.Current = versions[item.ID]
		if item.ID == "flyxmesh" {
			item.Current = appVersion
		} else if item.Current == "" && item.Error == "" {
			if _, err := a.coreBinary(item.ID); err == nil {
				item.Error = "无法识别已安装的内核版本"
			}
		}
		item.HasUpdate = compareVersion(item.Current, item.Latest) < 0
		if item.ID == "flyxmesh" && item.HasUpdate && selfUpdateSupported() && item.DownloadURL != "" && len(item.SHA256) == 64 {
			item.CanInstall = true
		}
	}
	return updateCheckResponse{CheckedAt: time.Now(), Items: items}
}

type githubRelease struct {
	Tag        string `json:"tag_name"`
	Draft      bool   `json:"draft"`
	Prerelease bool   `json:"prerelease"`
}

func fetchLatestRelease(ctx context.Context, client *http.Client, endpoint string) (version, failure string) {
	ctx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	var release githubRelease
	if failure := fetchReleaseJSON(ctx, client, endpoint, &release); failure != "" {
		return "", failure
	}
	if !releaseVersionPattern.MatchString(release.Tag) {
		return "", "未获取到有效的发布版本"
	}
	return release.Tag, ""
}

func fetchLatestClientRelease(ctx context.Context, client *http.Client, endpoint string) (version, failure string) {
	ctx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	const pageSize = 100
	for page := 1; ; page++ {
		var releases []githubRelease
		url := fmt.Sprintf("%s?per_page=%d&page=%d", endpoint, pageSize, page)
		if failure := fetchReleaseJSON(ctx, client, url, &releases); failure != "" {
			return "", failure
		}
		var best string
		for _, release := range releases {
			if release.Draft || release.Prerelease || !strings.HasPrefix(release.Tag, "client-v") {
				continue
			}
			version := strings.TrimPrefix(release.Tag, "client-")
			if releaseVersionPattern.MatchString(version) && !strings.Contains(version, "-") && (best == "" || compareVersion(best, version) < 0) {
				best = version
			}
		}
		if best != "" {
			return best, ""
		}
		if len(releases) < pageSize {
			return "", "未获取到有效的 FlyxMesh 发布版本"
		}
	}
}

func fetchReleaseJSON(ctx context.Context, client *http.Client, endpoint string, dest any) string {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return "无法发起版本检查"
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", appName)
	res, err := client.Do(req)
	if err != nil {
		return "无法连接 GitHub 发布接口"
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return fmt.Sprintf("GitHub 发布接口返回 HTTP %d", res.StatusCode)
	}
	if err := readJSONLimit(res.Body, dest, 8<<20); err != nil {
		return "未获取到有效的发布版本"
	}
	return ""
}
