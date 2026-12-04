//go:build !windows

package main

import (
	"encoding/json"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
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
		t.Fatal(http.Serve(listeners[0], http.NotFoundHandler()))
		return
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /configs", func(w http.ResponseWriter, _ *http.Request) { sendJSON(w, map[string]string{"mode": "rule"}) })
	mux.HandleFunc("PATCH /configs", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusNoContent) })
	mux.HandleFunc("GET /traffic", func(w http.ResponseWriter, _ *http.Request) { sendJSON(w, mihomoTraffic{}) })
	mux.HandleFunc("GET /logs", func(w http.ResponseWriter, r *http.Request) { <-r.Context().Done() })
	t.Fatal(http.ListenAndServe(config.Experimental.ClashAPI.Address, mux))
}

func TestFourEngineSwitchAndRollback(t *testing.T) {
	cfg := defaults()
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
		engine, env, name, profile, helper string
	}{
		{"mihomo", "MIHOMO_TEST_BIN", "Synthetic Mihomo", testMihomoProfile, "FLYX_MIHOMO_TEST_HELPER=1 TestMihomoHelperProcess"},
		{"singbox", "SINGBOX_TEST_BIN", "Synthetic sing-box", singProfile, "FLYX_TEST_CORE=singbox TestExternalHelperProcess"},
		{"xray", "XRAY_TEST_BIN", "Synthetic Xray", testXrayLink, "FLYX_TEST_CORE=xray TestExternalHelperProcess"},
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
		if err := a.action("import-"+item.engine, actionInput{Name: item.name, Texts: []string{item.profile}}); err != nil {
			t.Fatal(err)
		}
	}
	// Invalid authentication passes URI decoding but fails core startup.
	invalidXray := "vless://invalid-test-core@192.0.2.41:443?encryption=invalid-test-core#Invalid"
	if err := a.action("import-xray", actionInput{Name: "Bad Xray test", Texts: []string{invalidXray}}); err != nil {
		t.Fatal(err)
	}

	if err := a.setRunning(true); err != nil {
		t.Fatal(err)
	}
	for _, engine := range []string{"mihomo", "singbox", "xray", "https"} {
		if err := a.action("engine", actionInput{Engine: engine}); err != nil {
			t.Fatalf("switch to %s: %v", engine, err)
		}
		if current, _ := a.routing(); current.Engine != engine || !listenerReady(cfg.HTTPPort) || !listenerReady(cfg.SOCKSPort) {
			t.Fatalf("%s did not bind both ports", engine)
		}
		switch engine {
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
	if restored.XrayActive != initial.XrayActive || a.run == before || !listenerReady(initial.HTTPPort) || !listenerReady(initial.SOCKSPort) {
		t.Fatal("invalid Xray change did not restore the previous runtime")
	}
	before = a.run.(*xrayRuntime)
	feed := restored.clashFeed("mihomo")
	result, err := a.importFeedRules(feed.ID)
	if err != nil || result.Fallback != "proxy" || a.run == before {
		t.Fatalf("Clash rule import did not restart Xray: %+v %v", result, err)
	}
	if body, err := os.ReadFile(a.run.(*xrayRuntime).configPath); err != nil ||
		!strings.Contains(string(body), `"network": "tcp,udp"`) {
		t.Fatalf("Xray reload is missing the proxy fallback: %v", err)
	}
	if err := a.action("mode", actionInput{Mode: "direct"}); err != nil {
		t.Fatal(err)
	}
	if err := a.action("rules", actionInput{Rules: RuleText{Proxy: "example.test"}}); err != nil {
		t.Fatal(err)
	}
	if err := a.action("mode", actionInput{Mode: "rule"}); err != nil {
		t.Fatal(err)
	}
}
