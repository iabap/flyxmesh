package main

import (
	"archive/zip"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestCheckUpdatesUsesManifestAndSetsCanInstall(t *testing.T) {
	origManifest := updateManifestURL
	origVersion := appVersion
	origVariant := appVariant
	origEndpoints := make(map[string]string, len(updateEndpoints))
	for k, v := range updateEndpoints {
		origEndpoints[k] = v
	}
	t.Cleanup(func() {
		updateManifestURL = origManifest
		appVersion = origVersion
		appVariant = origVariant
		for k, v := range origEndpoints {
			updateEndpoints[k] = v
		}
	})

	payload := []byte("zip-bytes")
	sum := sha256.Sum256(payload)
	shaHex := hex.EncodeToString(sum[:])

	var server *httptest.Server
	server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/updates.json":
			http.Redirect(w, r, server.URL+"/cdn/updates.json", http.StatusFound)
		case "/cdn/updates.json":
			_ = json.NewEncoder(w).Encode(updateManifest{
				Schema: 1, GeneratedAt: time.Now().UTC().Format(time.RFC3339),
				Desktop: &manifestPlatform{
					Version:    "v2.0.0",
					Tag:        "client-v2.0.0",
					ReleaseURL: "https://github.com/iabap/flyxmesh/releases/tag/client-v2.0.0",
					Notes:      "测试更新说明",
					Assets: map[string]manifestAsset{
						desktopAssetKey(): {
							Name:   "FlyxMesh.zip",
							URL:    server.URL + "/FlyxMesh.zip",
							SHA256: shaHex,
							Size:   int64(len(payload)),
						},
					},
				},
			})
		case "/FlyxMesh.zip":
			http.Redirect(w, r, server.URL+"/cdn/FlyxMesh.zip", http.StatusFound)
		case "/cdn/FlyxMesh.zip":
			_, _ = w.Write(payload)
		default:
			_, _ = w.Write([]byte(`{"tag_name":"v1.0.0"}`))
		}
	}))
	defer server.Close()

	appVersion = "v1.3.2"
	appVariant = "full"
	updateManifestURL = server.URL + "/updates.json"
	updateEndpoints["mihomo"] = server.URL + "/mihomo"
	updateEndpoints["singbox"] = server.URL + "/singbox"
	updateEndpoints["xray"] = server.URL + "/xray"

	a := &app{cfg: defaults()}
	res := a.checkUpdates(t.Context())
	if len(res.Items) == 0 || res.Items[0].ID != "flyxmesh" {
		t.Fatalf("unexpected items: %+v", res.Items)
	}
	got := res.Items[0]
	if !got.HasUpdate || got.Latest != "v2.0.0" || got.SHA256 != shaHex || got.Notes != "测试更新说明" {
		t.Fatalf("manifest update fields not populated: %+v", got)
	}
	if got.CanInstall != selfUpdateSupported() {
		t.Fatalf("CanInstall = %v, want %v", got.CanInstall, selfUpdateSupported())
	}

	dest := filepath.Join(t.TempDir(), "downloaded.zip")
	actualSHA, size, err := downloadArchive(t.Context(), updateHTTPClient(0, 5*1e9), got.DownloadURL, dest, got.Size, nil)
	if err != nil {
		t.Fatalf("downloadUpdateArchive across redirect failed: %v", err)
	}
	if size != got.Size {
		t.Fatalf("downloaded size = %d, want %d", size, got.Size)
	}
	if actualSHA != shaHex {
		t.Fatalf("downloaded sha = %s, want %s", actualSHA, shaHex)
	}
}

func TestExtractZipSafeRejectsZipSlip(t *testing.T) {
	dir := t.TempDir()
	goodZip := filepath.Join(dir, "good.zip")
	writeTestZip(t, goodZip, map[string]string{"FlyxMesh/FlyxMesh.exe": "hello"})
	extractGood := filepath.Join(dir, "out-good")
	if err := extractUpdateArchive(t.Context(), goodZip, extractGood); err != nil {
		t.Fatalf("valid zip failed: %v", err)
	}
	data, err := os.ReadFile(filepath.Join(extractGood, "FlyxMesh", "FlyxMesh.exe"))
	if err != nil || string(data) != "hello" {
		t.Fatalf("unexpected extracted content: %q, %v", data, err)
	}

	badZip := filepath.Join(dir, "bad.zip")
	writeTestZip(t, badZip, map[string]string{"../escape.txt": "pwn"})
	if err := extractUpdateArchive(t.Context(), badZip, filepath.Join(dir, "out-bad")); err == nil || !strings.Contains(err.Error(), "非法路径") {
		t.Fatalf("expected zip-slip error, got: %v", err)
	}
}

func TestAllowedUpdateURL(t *testing.T) {
	orig := updateManifestURL
	t.Cleanup(func() { updateManifestURL = orig })
	updateManifestURL = "https://github.com/iabap/flyxmesh/releases/download/updates-manifest/updates.json"

	if !allowedUpdateURL("https://github.com/iabap/flyxmesh/releases/download/client-v1.3.3/FlyxMesh.zip") {
		t.Fatal("expected github.com HTTPS URL to be allowed")
	}
	if !allowedUpdateURL("https://release-assets.githubusercontent.com/some/asset.zip") {
		t.Fatal("expected githubusercontent.com HTTPS URL to be allowed")
	}
	if allowedUpdateURL("http://github.com/iabap/flyxmesh/releases/download/a/b.zip") {
		t.Fatal("expected non-HTTPS github.com URL to be rejected")
	}
	if allowedUpdateURL("https://evil.example.com/FlyxMesh.zip") {
		t.Fatal("expected untrusted host to be rejected")
	}
}

func writeTestZip(t *testing.T, path string, entries map[string]string) {
	t.Helper()
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	zw := zip.NewWriter(f)
	for name, body := range entries {
		w, err := zw.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := w.Write([]byte(body)); err != nil {
			t.Fatal(err)
		}
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
}
