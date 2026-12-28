package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestUpdatePackageTrust(t *testing.T) {
	old := updateManifestURL
	t.Cleanup(func() { updateManifestURL = old })
	updateManifestURL = "https://updates.example.org:8443/updates.json"
	for _, bad := range []string{
		"https://updates.example.org/file", "https://updates.example.org:9999/file", "https://github.com:444/file",
		"https://user@github.com/file", "https://github.com/file#fragment", "https://githubusercontent.com.example.org/file",
	} {
		if allowedUpdateURL(bad) {
			t.Errorf("accepted %q", bad)
		}
	}
	asset := manifestAsset{URL: "https://updates.example.org:8443/file?token=PRIVATE", Size: 30, SHA256: strings.Repeat("b", 64)}
	if reason := asset.problem(); reason != "" {
		t.Fatal(reason)
	}
	for _, edit := range []func(*manifestAsset){
		func(a *manifestAsset) { a.SHA256 = strings.Repeat("z", 64) },
		func(a *manifestAsset) { a.SHA256 = "" },
		func(a *manifestAsset) { a.Size = -1 },
		func(a *manifestAsset) { a.Size = maxUpdateArchiveBytes + 1 },
		func(a *manifestAsset) { a.URL = "https://example.org/release" },
	} {
		bad := asset
		edit(&bad)
		if bad.problem() == "" {
			t.Fatal("invalid asset marked installable")
		}
	}
	result, err := json.Marshal(updateItem{DownloadURL: asset.URL})
	if err != nil || strings.Contains(string(result), "PRIVATE") {
		t.Fatal("download URL leaked to UI")
	}
	updateManifestURL = "http://127.0.0.1:1350/updates.json"
	if allowedUpdateURL("http://127.0.0.1:1351/other") || !allowedUpdateURL("http://127.0.0.1:1350/file") {
		t.Fatal("loopback download must stay on configured origin")
	}
}

func TestUpdateStopsBeforeInstallingAndCannotCancelAfterHandoff(t *testing.T) {
	for _, installing := range []bool{false, true} {
		ctx, cancel := context.WithCancel(t.Context())
		job := &selfUpdateJob{attempt: 1, ctx: ctx, cancel: cancel}
		a := &app{updateJob: job, updateState: selfUpdateStatus{Phase: "extracting", Attempt: 1}}
		if err := a.cancelSelfUpdate(2); err == nil || ctx.Err() != nil {
			t.Fatal("unrelated cancel affected active job")
		}
		if installing {
			if err := a.updatePhase(job, "installing", 24, 24); err != nil {
				t.Fatal(err)
			}
			if err := a.cancelSelfUpdate(1); err == nil || ctx.Err() != nil {
				t.Fatal("cancel won after installation started")
			}
		} else {
			if err := a.cancelSelfUpdate(1); err != nil {
				t.Fatal(err)
			}
			if err := a.updatePhase(job, "installing", 24, 24); !errors.Is(err, context.Canceled) {
				t.Fatal("cancelled job entered installer")
			}
			if err := extractUpdateArchive(ctx, "missing", t.TempDir()); !errors.Is(err, context.Canceled) {
				t.Fatal("cancelled extraction touched local files")
			}
		}
		cancel()
	}
}

func TestUpdateRequiresConfirmedPackageAndCleansUpCancelledTransfers(t *testing.T) {
	if !selfUpdateSupported() {
		t.Skip("platform without a native installer")
	}
	oldManifest, oldVersion := updateManifestURL, appVersion
	t.Cleanup(func() { updateManifestURL, appVersion = oldManifest, oldVersion })
	appVersion = "v1.0.0"
	dir := t.TempDir()
	for _, key := range []string{"TMPDIR", "TMP", "TEMP"} {
		t.Setenv(key, dir)
	}
	expect := updateSelection{Version: "v1.1.0", Size: 128, SHA256: strings.Repeat("a", 64)}
	var requested atomic.Int32
	connected := make(chan struct{}, 2)
	closed := make(chan struct{}, 2)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/manifest" {
			sendJSON(w, updateManifest{Desktop: &manifestPlatform{Version: expect.Version,
				Assets: map[string]manifestAsset{desktopAssetKey(): {
					URL: "http://" + r.Host + "/binary", Size: expect.Size, SHA256: expect.SHA256,
				}}}})
			return
		}
		requested.Add(1)
		_, _ = w.Write([]byte("partial"))
		w.(http.Flusher).Flush()
		connected <- struct{}{}
		select {
		case <-r.Context().Done():
			closed <- struct{}{}
		case <-time.After(5 * time.Second):
		}
	}))
	defer server.Close()
	updateManifestURL = server.URL + "/manifest"
	a := &app{cfg: defaults(), path: filepath.Join(dir, "config.json")}
	defer a.stopSelfUpdate()
	handler := a.controlHandler("local.test", "token", func() { t.Error("unexpected installer handoff") })
	post := func(route string, payload any, authorized bool) int {
		body, _ := json.Marshal(payload)
		return updateTestRequest(handler, http.MethodPost, "/api/"+route, string(body), authorized).Code
	}
	if post("install-update", expect, false) != http.StatusUnauthorized ||
		post("install-update", updateSelection{}, true) != http.StatusBadRequest ||
		post("cancel-update", map[string]int{"attempt": 1}, false) != http.StatusUnauthorized {
		t.Fatal("invalid operation accepted")
	}
	for _, changed := range []updateSelection{
		{Version: "v1.1.1", Size: expect.Size, SHA256: expect.SHA256},
		{Version: expect.Version, Size: expect.Size, SHA256: strings.Repeat("b", 64)},
		{Version: expect.Version, Size: 129, SHA256: expect.SHA256},
	} {
		if post("install-update", changed, true) != 200 {
			t.Fatal("expected a manifest check")
		}
		a.updateMu.Lock()
		job := a.updateJob
		a.updateMu.Unlock()
		if job != nil {
			select {
			case <-job.done:
			case <-time.After(3 * time.Second):
				t.Fatal("timed out validating manifest")
			}
		}
		s := a.selfUpdateSnapshot()
		if s.Phase != "error" || !s.Recheck || requested.Load() != 0 {
			t.Fatalf("changed package downloaded: %+v", s)
		}
	}
	for i := 0; i < 2; i++ {
		if post("install-update", expect, true) != 200 {
			t.Fatal("retry did not start")
		}
		select {
		case <-connected:
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out starting transfer: %+v", a.selfUpdateSnapshot())
		}
		state := a.selfUpdateSnapshot()
		if state.Phase != "downloading" || post("install-update", expect, true) != 400 ||
			post("cancel-update", map[string]uint64{"attempt": state.Attempt - 1}, true) != 409 {
			t.Fatalf("transfer ownership lost: %+v", state)
		}
		if i == 0 {
			if post("cancel-update", map[string]uint64{"attempt": state.Attempt}, true) != 200 {
				t.Fatal("could not cancel update")
			}
			a.stopSelfUpdate()
		} else if err := a.shutdown(); err != nil {
			t.Fatal(err)
		}
		select {
		case <-closed:
		case <-time.After(2 * time.Second):
			t.Fatal("request still active after cancellation")
		}
		staged, _ := filepath.Glob(filepath.Join(dir, "flyxmesh-update-*"))
		if state = a.selfUpdateSnapshot(); state.Phase != "cancelled" || state.Error != "" || len(staged) > 0 {
			t.Fatalf("incomplete cancellation: %+v files:%v", state, staged)
		}
	}
	if requested.Load() != 2 {
		t.Fatalf("unexpected download count %d", requested.Load())
	}
}

func TestUpdateArchiveRequiresMatchingSize(t *testing.T) {
	previous := updateManifestURL
	t.Cleanup(func() { updateManifestURL = previous })
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/stream" {
			w.(http.Flusher).Flush()
		}
		_, _ = fmt.Fprint(w, "data")
	}))
	defer server.Close()
	updateManifestURL = server.URL + "/manifest"
	client := updateHTTPClient(0, 3*time.Second)
	defer client.CloseIdleConnections()
	for _, path := range []string{"/known", "/stream"} {
		for _, expected := range []int64{0, 3, 4, 5} {
			_, n, err := downloadArchive(t.Context(), client, server.URL+path, filepath.Join(t.TempDir(), "package"), expected, nil)
			if (err == nil) != (expected == 0 || expected == 4) || (err == nil && n != 4) {
				t.Fatalf("path %s size %d: got %d, %v", path, expected, n, err)
			}
		}
	}
}
