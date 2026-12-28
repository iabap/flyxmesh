//go:build !windows

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestExternalHelperProcess(t *testing.T) {
	engine := os.Getenv("FLYX_TEST_CORE")
	if engine == "" {
		return
	}
	body, err := os.ReadFile(os.Args[len(os.Args)-1])
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(body), "invalid-test-core") {
		t.Fatal("configured test failure")
	}
	var config struct {
		Inbounds []struct {
			ListenPort int `json:"listen_port"`
			Port       int `json:"port"`
		} `json:"inbounds"`
		Metrics struct {
			Address string `json:"listen"`
		} `json:"metrics"`
		Experimental struct {
			ClashAPI struct {
				Address string `json:"external_controller"`
			} `json:"clash_api"`
		} `json:"experimental"`
	}
	if err := json.Unmarshal(body, &config); err != nil {
		t.Fatal(err)
	}
	ports := make([]int, 0, len(config.Inbounds))
	for _, inbound := range config.Inbounds {
		ports = append(ports, max(inbound.Port, inbound.ListenPort))
	}
	listeners, err := reservePorts(ports...)
	if err != nil {
		t.Fatal(err)
	}
	defer closeListeners(listeners)
	if engine == "xray" {
		if config.Metrics.Address != "" {
			metrics := http.NewServeMux()
			metrics.HandleFunc("GET /debug/vars", func(w http.ResponseWriter, _ *http.Request) {
				_, _ = io.WriteString(w, `{"stats":{"inbound":{}}}`)
			})
			go func() { _ = http.ListenAndServe(config.Metrics.Address, metrics) }()
		}
		t.Fatal(http.Serve(listeners[0], http.NotFoundHandler()))
		return
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /configs", func(w http.ResponseWriter, _ *http.Request) { sendJSON(w, map[string]string{"mode": "rule"}) })
	mux.HandleFunc("PATCH /configs", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusNoContent) })
	mux.HandleFunc("GET /traffic", func(w http.ResponseWriter, _ *http.Request) { sendJSON(w, trafficRate{}) })
	mux.HandleFunc("GET /logs", func(w http.ResponseWriter, r *http.Request) { <-r.Context().Done() })
	t.Fatal(http.ListenAndServe(config.Experimental.ClashAPI.Address, mux))
}

func TestFourEngineSwitchAndRollback(t *testing.T) {
	setTestElevation(t, false)
	cfg := defaults()
	cfg.Engine, cfg.Settings.TUN = "singbox", true
	listeners, err := reservePorts(0, 0)
	if err != nil {
		t.Fatal(err)
	}
	cfg.HTTPPort, cfg.SOCKSPort = listenerPort(listeners[0]), listenerPort(listeners[1])
	closeListeners(listeners)
	dir := t.TempDir()
	a := &app{cfg: cfg, path: filepath.Join(dir, "pxlocal.json")}
	t.Cleanup(func() { _ = a.shutdown() })
	if err := os.Mkdir(filepath.Join(dir, "cores"), 0700); err != nil {
		t.Fatal(err)
	}
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	quote := func(s string) string { return "'" + strings.ReplaceAll(s, "'", "'\\''") + "'" }
	singProfile := testSingboxProfile
	if path := os.Getenv("FLYX_TEST_SINGBOX_PROFILE"); path != "" {
		body, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		singProfile = string(body)
	}
	real := make(map[string]string)
	for _, item := range []struct {
		engine, env, helper string
	}{
		{"mihomo", "MIHOMO_TEST_BIN", "FLYX_MIHOMO_TEST_HELPER=1 TestMihomoHelperProcess"},
		{"singbox", "SINGBOX_TEST_BIN", "FLYX_TEST_CORE=singbox TestExternalHelperProcess"},
		{"xray", "XRAY_TEST_BIN", "FLYX_TEST_CORE=xray TestExternalHelperProcess"},
	} {
		path := filepath.Join(dir, "cores", coreBinaryName(item.engine))
		real[item.engine] = os.Getenv(item.env)
		if bin := real[item.engine]; bin != "" {
			if err := os.Symlink(bin, path); err != nil {
				t.Fatal(err)
			}
		} else {
			env, test, _ := strings.Cut(item.helper, " ")
			script := "#!/bin/sh\n" + env + " exec " + quote(exe) + " -test.run '^" + test + "$' -- \"$@\"\n"
			if err := os.WriteFile(path, []byte(script), 0700); err != nil {
				t.Fatal(err)
			}
		}
	}
	// Invalid authentication passes URI decoding but fails core startup.
	invalidXray := "vless://invalid-test-core@192.0.2.41:443?encryption=invalid-test-core#Invalid"
	feed := Feed{ID: uniqueID(), Name: "Multi-core subscription", Kind: "flyx"}
	bodies := feedBodies{yaml: []byte(testMihomoProfile), singbox: []byte(singProfile), base64: []byte(testXrayLink + "\n" + invalidXray)}
	if err := a.saveFeed(feed, bodies, nil, false, false); err != nil {
		t.Fatal(err)
	}

	if err := a.setRunning(true); err != nil {
		t.Fatalf("saved TUN should not prevent non-elevated startup: %v", err)
	}
	a.mu.Lock()
	snapshot := a.statusLockedSnapshot()
	a.mu.Unlock()
	const warning = "当前未以管理员身份运行，已跳过 TUN 透明代理"
	if !snapshot.Running || snapshot.TUNActive || snapshot.Elevated {
		t.Fatalf("unexpected non-elevated startup: %+v", snapshot)
	}
	foundWarning := false
	for _, entry := range a.logs.list() {
		foundWarning = foundWarning || entry.Level == "WARN" && entry.Message == warning
	}
	if !foundWarning {
		t.Fatal("missing TUN downgrade warning")
	}
	for _, engine := range []string{"mihomo", "singbox", "xray", "https"} {
		if err := a.action("engine", actionInput{Engine: engine}); err != nil {
			t.Fatalf("switch to %s: %v", engine, err)
		}
		if current, _ := a.routing(); current.Engine != engine || !listenerReady(context.Background(), cfg.HTTPPort) || !listenerReady(context.Background(), cfg.SOCKSPort) {
			t.Fatalf("%s did not bind both ports", engine)
		}
		switch engine {
		case "mihomo":
			if real[engine] != "" {
				// Verify the bundled core actually publishes total counters.
				deadline := time.Now().Add(5 * time.Second)
				for {
					a.mu.Lock()
					usage := a.statusLockedSnapshot().Usage
					a.mu.Unlock()
					if usage != nil {
						break
					}
					if time.Now().After(deadline) {
						t.Fatal("Mihomo did not report cumulative totals")
					}
					time.Sleep(25 * time.Millisecond)
				}
			}
		case "singbox":
			checkSingbox(t, a, real[engine])
		case "xray":
			checkXray(t, a, real[engine])
		}
	}
}

func checkSingbox(t *testing.T, a *app, binary string) {
	t.Helper()
	if err := a.action("mode", actionInput{Mode: "global"}); err != nil {
		t.Fatal(err)
	}
	if binary != "" {
		run := a.run.(*mihomoRuntime)
		output, err := exec.CommandContext(t.Context(), binary, "check", "-c", run.configPath).CombinedOutput()
		if err != nil {
			t.Fatalf("sing-box check: %v\n%s", err, output)
		}
		var response struct{ Mode string }
		if err := run.controller.request(t.Context(), http.MethodGet, "/configs", nil, &response); err != nil || response.Mode != "global" {
			t.Fatalf("sing-box mode: %q %v", response.Mode, err)
		}
		proxies, err := run.controller.proxies(t.Context())
		group := proxies["节点选择"]
		if err != nil || len(group.All) == 0 {
			t.Fatalf("sing-box proxies: %+v %v", proxies, err)
		}
		target := group.All[len(group.All)-1]
		if err := run.controller.selectProxy(t.Context(), "节点选择", target); err != nil {
			t.Fatal(err)
		}
		proxies, err = run.controller.proxies(t.Context())
		if err != nil || proxies["节点选择"].Now != target {
			t.Fatalf("sing-box selection: %+v %v", proxies["节点选择"], err)
		}
		_, err = run.overview(t.Context())
		if err != nil {
			t.Fatalf("sing-box connections: %v", err)
		}
		a.mu.Lock()
		usage := a.statusLockedSnapshot().Usage
		a.mu.Unlock()
		if usage == nil {
			t.Fatal("sing-box overview missing cumulative totals")
		}
	}
	if err := a.action("mode", actionInput{Mode: "rule"}); err != nil {
		t.Fatal(err)
	}
}

func checkXray(t *testing.T, a *app, binary string) {
	t.Helper()
	before := a.run.(*xrayRuntime)
	if binary != "" {
		output, err := exec.CommandContext(t.Context(), binary, "run", "-test", "-config", before.configPath).CombinedOutput()
		if err != nil {
			t.Fatalf("Xray config test: %v\n%s", err, output)
		}
	}
	initial, _ := a.routing()
	nodes := a.xrayNodes(initial)
	if err := a.action("xray-select", actionInput{ID: nodes[1].ID}); err == nil {
		t.Fatal("invalid Xray node should fail and trigger rollback")
	}
	restored, _ := a.routing()
	if restored.XrayActive != initial.XrayActive || a.run == before || !listenerReady(context.Background(), initial.HTTPPort) || !listenerReady(context.Background(), initial.SOCKSPort) {
		t.Fatal("invalid Xray change did not restore the previous runtime")
	}
	before = a.run.(*xrayRuntime)
	if body, err := os.ReadFile(before.configPath); err != nil ||
		!strings.Contains(string(body), `"network": "tcp,udp"`) {
		t.Fatalf("Xray did not automatically inherit subscription proxy fallback: %v", err)
	}
	if err := a.action("custom-rules", actionInput{CustomRules: []CustomRule{{Type: "domain", Value: "example.test", Action: "direct", Enabled: true}}}); err != nil {
		t.Fatal(err)
	}
	if a.run == before {
		t.Fatal("custom rule change did not restart Xray")
	}
	if body, err := os.ReadFile(a.run.(*xrayRuntime).configPath); err != nil ||
		!strings.Contains(string(body), "full:example.test") {
		t.Fatalf("Xray reload is missing custom rule: %v", err)
	}
	if err := a.action("mode", actionInput{Mode: "direct"}); err != nil {
		t.Fatal(err)
	}
	checkXrayTraffic(t, a, binary != "")
	if err := a.action("mode", actionInput{Mode: "rule"}); err != nil {
		t.Fatal(err)
	}
}

func checkXrayTraffic(t *testing.T, a *app, realCore bool) {
	t.Helper()
	control := a.controlHandler("127.0.0.1:1", "test-token", nil)
	waitForTraffic := func(want func(trafficRate) bool) {
		t.Helper()
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			r := httptest.NewRequest(http.MethodGet, "/api/status", nil)
			r.Host = "127.0.0.1:1"
			r.Header.Set("X-PxLocal-Token", "test-token")
			w := httptest.NewRecorder()
			control.ServeHTTP(w, r)
			var snapshot status
			if err := json.Unmarshal(w.Body.Bytes(), &snapshot); err != nil || !snapshot.Running {
				t.Fatalf("invalid Xray status: %d %s", w.Code, w.Body.String())
			}
			if snapshot.Traffic != nil && want(*snapshot.Traffic) {
				if snapshot.Usage == nil || snapshot.Traffic.Down > 0 && (snapshot.Usage.Down <= 0 || snapshot.Usage.Up <= 0) {
					t.Fatal("Xray status missing cumulative totals")
				}
				return
			}
			time.Sleep(25 * time.Millisecond)
		}
		t.Fatal("expected Xray traffic rates were not reported")
	}
	idle := func(rate trafficRate) bool { return rate.Up == 0 && rate.Down == 0 }
	waitForTraffic(idle)
	if !realCore {
		return
	}

	payload := bytes.Repeat([]byte("x"), 32<<10)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		_, _ = w.Write(payload)
	}))
	defer server.Close()
	cfg, _ := a.routing()
	for _, proxy := range []url.URL{
		{Scheme: "http", Host: localAddress(cfg.HTTPPort)},
		{Scheme: "socks5", Host: localAddress(cfg.SOCKSPort)},
	} {
		transport := &http.Transport{Proxy: http.ProxyURL(&proxy)}
		client := &http.Client{Transport: transport, Timeout: 3 * time.Second}
		res, err := client.Post(server.URL, "application/octet-stream", bytes.NewReader(payload))
		if err != nil {
			transport.CloseIdleConnections()
			t.Fatal(err)
		}
		n, err := io.Copy(io.Discard, res.Body)
		res.Body.Close()
		transport.CloseIdleConnections()
		if err != nil || res.StatusCode != http.StatusOK || n != int64(len(payload)) {
			t.Fatalf("%s transfer: HTTP %d, %d bytes, %v", proxy.Scheme, res.StatusCode, n, err)
		}
		waitForTraffic(func(rate trafficRate) bool { return rate.Up > 0 && rate.Down > 0 })
		waitForTraffic(idle)
	}
}
