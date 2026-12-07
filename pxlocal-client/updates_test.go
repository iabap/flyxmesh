package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestCompareVersion(t *testing.T) {
	for _, test := range []struct {
		current, latest string
		want            int
	}{
		{"v1.19.34", "1.19.35", -1},
		{"1.14.7", "v1.14.7", 0},
		{"26.11.9", "v26.11.9", 0},
		{"v26.11.10", "v26.11.9", 1},
		{" 1.0.0 ", "v1.0.0+build.2", 0},
		{"1.0.0-beta.2", "1.0.0-beta.10", -1},
		{"1.0.0-rc2", "1.0.0-rc10", -1},
		{"1.0.0-rc1", "1.0.0", -1},
		{"1.0.0", "1.0.0-rc.1", 1},
		{"1.0.0-alpha", "1.0.0-alpha.1", -1},
		{"1.0.0-1", "1.0.0-rc1", -1},
		{"", "v1.19.34", 0},
		{"dev", "v1.19.34", 0},
		{"1.0.0", "无效", 0},
	} {
		if order := compareVersion(test.current, test.latest); order != test.want {
			t.Errorf("compareVersion(%q, %q) = %d, want %d", test.current, test.latest, order, test.want)
		}
	}
}

func updateTestRequest(handler http.Handler, method, path, body string, authorized bool) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, path, strings.NewReader(body))
	r.Host = "local.test"
	if authorized {
		r.Header.Set("X-PxLocal-Token", "token")
	}
	w := httptest.NewRecorder()
	handler.ServeHTTP(w, r)
	return w
}

func TestCheckUpdatesHTTP(t *testing.T) {
	originalEndpoints, originalVersion, originalManifest := updateEndpoints, appVersion, updateManifestURL
	t.Cleanup(func() {
		updateEndpoints, appVersion, updateManifestURL = originalEndpoints, originalVersion, originalManifest
	})
	appVersion = "v1.0.0"
	updateManifestURL = ""

	for _, proxied := range []bool{false, true} {
		t.Run(fmt.Sprintf("proxied=%t", proxied), func(t *testing.T) {
			var count atomic.Int32
			allStarted := make(chan struct{})
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.IsAbs() != proxied || r.Header.Get("User-Agent") != appName ||
					r.Header.Get("Accept") != "application/vnd.github+json" || r.Method != http.MethodGet {
					t.Errorf("unexpected release request: %s %s", r.Method, r.URL)
				}
				if count.Add(1) == 4 {
					close(allStarted)
				}
				select {
				case <-allStarted:
				case <-time.After(2 * time.Second):
					t.Error("release checks did not run concurrently")
				}
				switch r.URL.Path {
				case "/flyxmesh":
					sendJSON(w, []githubRelease{
						{Tag: "v99.0.0"},
						{Tag: "client-v9.0.0-rc.1", Prerelease: true},
						{Tag: "client-v2.0.0"},
					})
				case "/singbox":
					w.WriteHeader(http.StatusTooManyRequests)
				case "/xray":
					sendJSON(w, map[string]string{"tag_name": "https://do-not-trust.invalid"})
				default:
					sendJSON(w, map[string]string{"tag_name": "v2.0.0", "html_url": "https://do-not-trust.invalid"})
				}
			}))
			defer server.Close()
			endpoint := server.URL
			cfg := defaults()
			a := &app{cfg: cfg, path: filepath.Join(t.TempDir(), "pxlocal.json")}
			if proxied {
				a.cfg.HTTPPort = listenerPort(server.Listener)
				a.run = &proxyRuntime{}
				endpoint = "http://release-test.invalid"
			}
			updateEndpoints = make(map[string]string, 4)
			for id := range originalEndpoints {
				updateEndpoints[id] = endpoint + "/" + id
			}
			handler := a.controlHandler("local.test", "token", func() {})
			if count.Load() != 0 {
				t.Fatal("updates checked before user action")
			}
			w := updateTestRequest(handler, http.MethodPost, "/api/check-updates", "{}", false)
			if w.Code != http.StatusUnauthorized || count.Load() != 0 {
				t.Fatalf("unauthorized check: %d", w.Code)
			}
			w = updateTestRequest(handler, http.MethodPost, "/api/check-updates", "{}", true)
			var result updateCheckResponse
			if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &result) != nil || len(result.Items) != 4 || result.CheckedAt.IsZero() {
				t.Fatalf("update result: %d %s", w.Code, w.Body)
			}
			client, mihomo, singbox, xray := result.Items[0], result.Items[1], result.Items[2], result.Items[3]
			if client.ID != "flyxmesh" || client.Current != appVersion || client.Latest != "v2.0.0" || !client.HasUpdate ||
				mihomo.ID != "mihomo" || mihomo.Current != "" || mihomo.HasUpdate || mihomo.Latest != "v2.0.0" ||
				singbox.ID != "singbox" || !strings.Contains(singbox.Error, "HTTP 429") ||
				xray.ID != "xray" || xray.Latest != "" || xray.Error == "" ||
				strings.Contains(w.Body.String(), "do-not-trust.invalid") {
				t.Fatalf("unexpected version data: %+v", result.Items)
			}
			for _, item := range result.Items {
				if item.URL != releasePage(item.ID) || !strings.HasPrefix(item.URL, "https://github.com/") {
					t.Fatalf("unexpected release page: %+v", item)
				}
			}
		})
	}
}

func TestOpenReleaseWhitelist(t *testing.T) {
	handler := (&app{}).controlHandler("local.test", "token", func() {})
	if w := updateTestRequest(handler, http.MethodPost, "/api/open-release", `{"id":"mihomo"}`, false); w.Code != http.StatusUnauthorized {
		t.Fatalf("unauthorized open release: %d", w.Code)
	}
	for _, body := range []string{
		`{"id":"https://github.com/MetaCubeX/mihomo/releases"}`,
		`{"id":"file:///tmp/secret"}`,
		`{"id":"mihomo/../xray"}`,
		`{"url":"https://example.com"}`,
	} {
		if w := updateTestRequest(handler, http.MethodPost, "/api/open-release", body, true); w.Code != http.StatusBadRequest {
			t.Fatalf("whitelist accepted %s: %d", body, w.Code)
		}
	}
}
