package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestSpeedTestDownloadLimit(t *testing.T) {
	payload := strings.Repeat("x", speedTestLimit+4096)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(w, payload)
	}))
	defer server.Close()

	ctx, cancel := context.WithTimeout(t.Context(), speedTestTimeout)
	defer cancel()
	result := downloadSpeedTest(ctx, t.Context(), server.Client(), "node", server.URL)
	if result.Error != "" || result.Bytes != speedTestLimit || result.ID != "node" ||
		result.DurationMS <= 0 || result.BytesPerSec <= 0 || result.Mbps <= 0 {
		t.Fatalf("download limit: %+v", result)
	}
}

func TestSpeedTestPartialTimeout(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, "partial")
		w.(http.Flusher).Flush()
		<-r.Context().Done()
	}))
	defer server.Close()

	ctx, cancel := context.WithTimeout(t.Context(), 200*time.Millisecond)
	defer cancel()
	result := downloadSpeedTest(ctx, t.Context(), server.Client(), "node", server.URL)
	if ctx.Err() != context.DeadlineExceeded || result.Error != "" || result.Bytes != 7 ||
		result.DurationMS <= 0 || result.DurationMS > 250 || result.Mbps <= 0 {
		t.Fatalf("partial timeout: %+v (%v)", result, ctx.Err())
	}
}

func TestSpeedTestRequestCancelAndSlot(t *testing.T) {
	sent := make(chan struct{})
	stopped := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, "partial")
		w.(http.Flusher).Flush()
		close(sent)
		<-r.Context().Done()
		close(stopped)
	}))
	defer server.Close()
	setSpeedTestURL(t, server.URL)
	app := &app{cfg: defaults()}
	app.cfg.Profiles = []Profile{{ID: "node"}}
	var released atomic.Bool
	env := matrixProbeEnv{openNode: func(context.Context, string, Profile, xrayNode) (*http.Client, func(), error) {
		return server.Client(), func() { released.Store(true) }, nil
	}}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	result := make(chan speedTestResult, 1)
	go func() { result <- app.speedTest(ctx, "node", env) }()
	waitSpeedTestSignal(t, sent)
	if busy := app.speedTest(t.Context(), "node", env); !strings.Contains(busy.Error, "正在测带宽") {
		t.Fatalf("concurrent request: %+v", busy)
	}
	cancel()
	select {
	case got := <-result:
		if got.Error != "带宽测速已取消" || !released.Load() {
			t.Fatalf("cancel result: %+v, released=%t", got, released.Load())
		}
	case <-time.After(time.Second):
		t.Fatal("request did not cancel")
	}
	waitSpeedTestSignal(t, stopped)
}

func setSpeedTestURL(t *testing.T, url string) {
	t.Helper()
	previous := speedTestURL
	speedTestURL = url
	t.Cleanup(func() { speedTestURL = previous })
}

func waitSpeedTestSignal(t *testing.T, signal <-chan struct{}) {
	t.Helper()
	select {
	case <-signal:
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for test download")
	}
}

func TestSpeedTestHTTPAuthAndPrivacy(t *testing.T) {
	const private = "https://private-user:node-password@hidden.invalid/203.0.113.44"
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/fail":
			w.WriteHeader(http.StatusServiceUnavailable)
			_, _ = io.WriteString(w, private)
		case "/empty":
			w.WriteHeader(http.StatusOK)
		default:
			_, _ = io.WriteString(w, "payload")
		}
	}))
	defer server.Close()
	setSpeedTestURL(t, server.URL)
	a := &app{cfg: defaults(), run: &proxyRuntime{}}
	a.cfg.Active = "current"
	a.cfg.Profiles = []Profile{{ID: "current"}, {ID: "test", Password: "node-password"}}
	currentRun := a.run
	var opened int
	env := matrixProbeEnv{openNode: func(_ context.Context, _ string, profile Profile, _ xrayNode) (*http.Client, func(), error) {
		opened++
		if profile.ID != "test" {
			return nil, nil, errors.New(private)
		}
		return server.Client(), server.Client().CloseIdleConnections, nil
	}}
	handler := a.controlHandlerWithMatrix("local.test", "token", func() {}, env)
	request := func(method, path, body string, authorized bool) *httptest.ResponseRecorder {
		return updateTestRequest(handler, method, path, body, authorized)
	}
	if w := request(http.MethodPost, "/api/speedtest", `{"id":"test"}`, false); w.Code != 401 || opened != 0 {
		t.Fatalf("unauthorized: HTTP %d, opened=%d", w.Code, opened)
	}
	for _, test := range []struct{ id, path, failure string }{
		{"test", "/", ""},
		{"test", "/fail", "测速下载返回 HTTP 503"},
		{"test", "/empty", "测速下载未收到数据"},
		{"current", "/", "无法建立隔离测速连接"},
		{private, "/", "未找到可测速的真实节点"},
	} {
		speedTestURL = server.URL + test.path
		w := request(http.MethodPost, "/api/speedtest", fmt.Sprintf(`{"id":%q}`, test.id), true)
		var result speedTestResult
		if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &result) != nil || result.Error != test.failure ||
			(test.failure == "" && result.Bytes != 7) ||
			(test.id == private && result.ID != "") || strings.Contains(w.Body.String(), server.URL) ||
			strings.Contains(w.Body.String(), "node-password") || strings.Contains(w.Body.String(), "203.0.113.44") {
			t.Fatalf("speedtest response: HTTP %d %+v", w.Code, result)
		}
	}
	for _, path := range []string{"/api/logs", "/api/diagnostics"} {
		w := request(http.MethodGet, path, "", true)
		if w.Code != 200 || strings.Contains(w.Body.String(), "node-password") ||
			strings.Contains(w.Body.String(), server.URL) || strings.Contains(w.Body.String(), "203.0.113.44") {
			t.Fatalf("private data in %s", path)
		}
	}
	if a.run != currentRun || a.cfg.Active != "current" || opened != 4 || len(a.logs.list()) != 0 {
		t.Fatal("bandwidth test modified the main runtime or logs")
	}
}

func TestSpeedTestIsolatedClash(t *testing.T) {
	var selected atomic.Value
	var stops, opens atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/proxies":
			_, _ = io.WriteString(w, `{"proxies":{"isolated":{"type":"Selector","all":["node","nested","alias"]},
				"node":{"type":"Shadowsocks"},"nested":{"type":"Selector","all":["node"]},"alias":{"type":"Direct"}}}`)
		case "/proxies/isolated":
			var body struct{ Name string }
			_ = json.NewDecoder(r.Body).Decode(&body)
			selected.Store(body.Name)
			w.WriteHeader(http.StatusNoContent)
		case "/download":
			if selected.Load() != "node" {
				w.WriteHeader(http.StatusForbidden)
				return
			}
			_, _ = io.WriteString(w, "clash")
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer server.Close()
	address := strings.TrimPrefix(server.URL, "http://")
	port := listenerPort(server.Listener)
	setSpeedTestURL(t, server.URL+"/download")
	a := &app{cfg: defaults(), run: &proxyRuntime{}}
	a.cfg.Engine = "mihomo"
	env := matrixProbeEnv{openClash: func(context.Context, Config) (*matrixClash, error) {
		opens.Add(1)
		controller := newMihomoController(address, "secret")
		return &matrixClash{controller: controller, proxyPort: port, group: "isolated", stop: func() {
			controller.client.CloseIdleConnections()
			stops.Add(1)
		}}, nil
	}}
	for _, id := range []string{"DIRECT", "REJECT", "nested", "alias"} {
		if result := a.speedTest(t.Context(), id, env); result.Error != "未找到可测速的真实节点" {
			t.Fatalf("accepted %s: %+v", id, result)
		}
	}
	if result := a.speedTest(t.Context(), "node", env); result.Error != "" || result.Bytes != 5 {
		t.Fatalf("isolated test: %+v", result)
	}
	if selected.Load() != "node" || opens.Load() != 3 || stops.Load() != 3 {
		t.Fatal("selection or isolated core cleanup failed")
	}
}
