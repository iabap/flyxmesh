//go:build !windows

package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

func TestMihomoHelperProcess(t *testing.T) {
	if os.Getenv("FLYX_MIHOMO_TEST_HELPER") != "1" {
		return
	}
	body, err := os.ReadFile(os.Args[len(os.Args)-1])
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(body), "INVALID-TEST-RULE") {
		t.Fatal("invalid test rule")
	}
	cfg, err := readMihomoYAML(body)
	if err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{"port", "socks-port"} {
		listener, err := net.Listen("tcp4", localAddress(cfg[key].(int)))
		if err != nil {
			t.Fatal(err)
		}
		defer listener.Close()
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /configs", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+cfg["secret"].(string) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		sendJSON(w, map[string]any{"port": cfg["port"], "socks-port": cfg["socks-port"]})
	})
	var mu sync.Mutex
	selected := "DIRECT"
	mux.HandleFunc("GET /proxies", func(w http.ResponseWriter, _ *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		sendJSON(w, map[string]any{"proxies": map[string]mihomoProxy{
			"Sample group": {Type: "Selector", Now: selected, All: []string{"DIRECT", "REJECT"}},
		}})
	})
	mux.HandleFunc("PUT /proxies/Sample%20group", func(w http.ResponseWriter, r *http.Request) {
		var input struct{ Name string }
		if err := json.NewDecoder(r.Body).Decode(&input); err != nil {
			http.Error(w, "bad selection", http.StatusBadRequest)
			return
		}
		mu.Lock()
		selected = input.Name
		mu.Unlock()
		w.WriteHeader(http.StatusNoContent)
	})
	mux.HandleFunc("GET /traffic", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintln(w, `{"up":0,"down":0}`)
		<-r.Context().Done()
	})
	mux.HandleFunc("GET /logs", func(w http.ResponseWriter, r *http.Request) { <-r.Context().Done() })
	t.Fatal(http.ListenAndServe(cfg["external-controller"].(string), mux))
}

func TestEngineSwitchReleasesPortsAndFallback(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "pxlocal.json")
	cfg := defaults()
	httpListener, err := net.Listen("tcp4", localAddress(0))
	if err != nil {
		t.Fatal(err)
	}
	socksListener, err := net.Listen("tcp4", localAddress(0))
	if err != nil {
		_ = httpListener.Close()
		t.Fatal(err)
	}
	cfg.HTTPPort, cfg.SOCKSPort = httpListener.Addr().(*net.TCPAddr).Port, socksListener.Addr().(*net.TCPAddr).Port
	_ = httpListener.Close()
	_ = socksListener.Close()
	a := &app{cfg: cfg, path: path}
	if err := a.action("import-mihomo", actionInput{Texts: []string{testMihomoProfile}}); err != nil {
		t.Fatal(err)
	}
	if err := a.setRunning(true); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = a.shutdown() })

	if err := a.action("engine", actionInput{Engine: "mihomo"}); err == nil || !strings.Contains(err.Error(), "可切换至内置 HTTPS") {
		t.Fatalf("expected missing binary error: %v", err)
	}
	if active, _ := a.routing(); active.Engine != "https" || !listenerReady(context.Background(), cfg.HTTPPort) {
		t.Fatal("missing Mihomo took the HTTPS engine offline")
	}

	core := filepath.Join(dir, "cores", "mihomo")
	if err := os.Mkdir(filepath.Dir(core), 0700); err != nil {
		t.Fatal(err)
	}
	binary := os.Getenv("MIHOMO_TEST_BIN")
	if binary != "" {
		if err := os.Symlink(binary, core); err != nil {
			t.Fatal(err)
		}
	} else {
		exe, err := os.Executable()
		if err != nil {
			t.Fatal(err)
		}
		quoted := "'" + strings.ReplaceAll(exe, "'", "'\\''") + "'"
		script := "#!/bin/sh\nFLYX_MIHOMO_TEST_HELPER=1 exec " + quoted + " -test.run '^TestMihomoHelperProcess$' -- \"$@\"\n"
		if err := os.WriteFile(core, []byte(script), 0700); err != nil {
			t.Fatal(err)
		}
	}
	if err := a.action("engine", actionInput{Engine: "mihomo"}); err != nil {
		t.Fatal(err)
	}
	a.mu.Lock()
	run, ok := a.run.(*mihomoRuntime)
	a.mu.Unlock()
	if !ok || !listenerReady(context.Background(), cfg.HTTPPort) || !listenerReady(context.Background(), cfg.SOCKSPort) {
		t.Fatal("Mihomo did not take over both listening ports")
	}
	if err := a.setRunning(false); err != nil {
		t.Fatal(err)
	}
	if _, err := a.mihomoAction(t.Context(), "mihomo-select", actionInput{Group: "Sample group", Name: "REJECT"}); err != nil {
		t.Fatal(err)
	}
	if err := a.setRunning(true); err != nil {
		t.Fatal(err)
	}
	run = a.run.(*mihomoRuntime)
	if proxies, err := run.controller.proxies(t.Context()); err != nil || proxies["Sample group"].Now != "REJECT" {
		t.Fatalf("Mihomo startup did not restore the offline selection: %+v %v", proxies, err)
	}
	if _, err := a.mihomoAction(t.Context(), "mihomo-select", actionInput{Group: "Sample group", Name: "DIRECT"}); err != nil {
		t.Fatal(err)
	}
	if saved, err := loadConfig(a.path); err != nil || saved.XrayGroups["Sample group"] != "DIRECT" || a.run != run {
		t.Fatalf("live selection did not persist without restarting: %+v %v", saved.XrayGroups, err)
	}
	if binary != "" {
		if err := a.action("mode", actionInput{Mode: "global"}); err != nil {
			t.Fatal(err)
		}
		if err := run.controller.selectProxy(t.Context(), "Sample group", "REJECT"); err != nil {
			t.Fatal(err)
		}
		proxies, err := run.controller.proxies(t.Context())
		if err != nil || proxies["Sample group"].Now != "REJECT" {
			t.Fatalf("real controller selection: %+v %v", proxies, err)
		}
		rules, err := run.controller.rules(t.Context())
		if err != nil || len(rules) != 1 || rules[0].Proxy != "Sample group" {
			t.Fatalf("real controller rules: %+v %v", rules, err)
		}
	}
	bad := strings.Replace(testMihomoProfile, "MATCH,Sample group", "INVALID-TEST-RULE,Sample group", 1)
	if err := a.action("import-mihomo", actionInput{Texts: []string{bad}}); err == nil {
		t.Fatal("invalid active profile should fail and restore the running engine")
	}
	a.mu.Lock()
	restored, ok := a.run.(*mihomoRuntime)
	a.mu.Unlock()
	if !ok || restored == run || !listenerReady(context.Background(), cfg.HTTPPort) || !listenerReady(context.Background(), cfg.SOCKSPort) {
		t.Fatal("failed profile reload did not restore Mihomo")
	}
	if err := a.action("engine", actionInput{Engine: "https"}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-restored.process.done:
	default:
		t.Fatal("Mihomo still running after switching back")
	}
	if err := a.setRunning(false); err != nil {
		t.Fatal(err)
	}
	if listenerReady(context.Background(), cfg.HTTPPort) || listenerReady(context.Background(), cfg.SOCKSPort) {
		t.Fatal("proxy ports are still listening")
	}
	if _, err := os.Stat(run.configPath); !os.IsNotExist(err) {
		t.Fatalf("runtime config (including controller secret) still present: %v", err)
	}
}
