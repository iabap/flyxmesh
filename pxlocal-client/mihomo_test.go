package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"go.yaml.in/yaml/v3"
)

const testMihomoProfile = `
proxies: []
proxy-groups:
  - name: Sample group
    type: select
    proxies: [DIRECT, REJECT]
rules:
  - MATCH,Sample group
`

func TestSubscriptionHeaders(t *testing.T) {
	headers := http.Header{
		"Subscription-Userinfo":   {"Upload=12; download=34; total=0; expire=2000000000; unused=1"},
		"Profile-Update-Interval": {"0.5"},
	}
	meta := withSubscriptionHeaders(nil, headers)
	if meta == nil || *meta.UploadBytes != 12 || *meta.DownloadBytes != 34 || *meta.TotalBytes != 0 ||
		*meta.ExpireTime != 2000000000 || (Feed{Meta: meta}).syncInterval() != 30*time.Minute {
		t.Fatalf("unexpected metadata: %+v", meta)
	}
	initial := int64(42)
	headers.Set("Subscription-Userinfo", "upload=5; download=4; total=bad; expire=-1")
	meta = withSubscriptionHeaders(&subscriptionMeta{UploadBytes: &initial, UpdateIntervalHours: 12}, headers)
	if *meta.UploadBytes != 42 || *meta.DownloadBytes != 4 || meta.TotalBytes != nil || meta.ExpireTime != nil || meta.UpdateIntervalHours != 12 {
		t.Fatalf("body metadata and headers were not merged: %+v", meta)
	}
	if got := withSubscriptionHeaders(nil, http.Header{"Subscription-Userinfo": {"upload=garbage; expire=-2"}}); got != nil {
		t.Fatalf("invalid headers generated metadata: %+v", got)
	}
}

func TestDualSubscriptionAndPersistentDenial(t *testing.T) {
	denied := make(chan struct{})
	panel := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Profile-Update-Interval", "2")
		w.Header().Set("Subscription-Userinfo", "upload=11; download=22; total=300; expire=2000000000")
		switch r.URL.Query().Get("format") {
		case "pxlocal":
			select {
			case <-denied:
				http.Error(w, "⚠️ 订阅已停用，请联系管理员", http.StatusForbidden)
			default:
				_, _ = io.WriteString(w, `{"version":1,"name":"Synthetic feed","nodes":[],"subscription":{"download_bytes":10}}`)
			}
		case "clash", "singbox", "base64":
			agent := "FlyxMesh/1 Mihomo"
			if r.URL.Query().Get("format") == "singbox" {
				agent = "FlyxMesh/1 sing-box/1.14.7"
			}
			if r.UserAgent() != agent {
				t.Errorf("unexpected subscription User-Agent: %q", r.UserAgent())
			}
			if r.Header.Get("X-Flyxmesh-Subscription") != "1" {
				t.Error("core request did not opt in to explicit denial")
			}
			switch r.URL.Query().Get("format") {
			case "singbox":
				_, _ = io.WriteString(w, testSingboxProfile)
			case "base64":
				_, _ = io.WriteString(w, testXrayLink)
			default:
				_, _ = io.WriteString(w, testMihomoProfile)
			}
		default:
			if r.URL.Path != "/third-party" {
				t.Errorf("unexpected URL %s", r.URL)
			}
			_, _ = io.WriteString(w, testMihomoProfile)
		}
	}))
	defer panel.Close()
	path := filepath.Join(t.TempDir(), "pxlocal.json")
	a := &app{cfg: defaults(), path: path}
	ctx := context.Background()
	if err := a.importFeed(ctx, "subscribe", actionInput{Link: panel.URL + "/api/v1/open_api/sub/example"}); err != nil {
		t.Fatal(err)
	}
	feed := a.cfg.Feeds[0]
	if feed.Kind != "flyx" || a.cfg.MihomoFeed != feed.ID || a.cfg.SingboxFeed != feed.ID || len(a.xrayNodes(a.cfg)) != 1 || !feed.AutoSync || len(a.cfg.Profiles) != 0 ||
		*feed.Meta.UploadBytes != 11 || *feed.Meta.DownloadBytes != 10 || feed.Meta.UpdateIntervalHours != 2 {
		t.Fatalf("unexpected dual subscription: %+v", a.cfg)
	}
	if content, err := os.ReadFile(a.profilePath(feed)); err != nil || string(content) != testMihomoProfile {
		t.Fatalf("YAML cache: %v", err)
	}

	close(denied)
	if err := a.importFeed(ctx, "sync", actionInput{ID: feed.ID}); err == nil || !strings.Contains(err.Error(), "订阅已停用") {
		t.Fatalf("expected a localized denial: %v", err)
	}
	persisted, err := loadConfig(path)
	if err != nil {
		t.Fatal(err)
	}
	current := persisted.Feeds[0]
	if current.YAML != feed.YAML || !current.SyncedAt.Equal(feed.SyncedAt) || !strings.Contains(current.SyncError, "订阅已停用") {
		t.Fatalf("failed sync did not preserve YAML or persist the reason: %+v", current)
	}

	if err := a.importFeed(ctx, "subscribe", actionInput{Link: panel.URL + "/third-party"}); err != nil {
		t.Fatal(err)
	}
	third := a.cfg.Feeds[1]
	if third.Kind != "mihomo" || third.YAML == "" || *third.Meta.TotalBytes != 300 {
		t.Fatalf("unexpected third-party profile: %+v", third)
	}
	if err := a.action("delete-feed", actionInput{ID: third.ID}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(a.profilePath(third)); !os.IsNotExist(err) {
		t.Fatalf("deleted profile cache is still present: %v", err)
	}
}

func TestFLYXRejectsInvalidXrayRefresh(t *testing.T) {
	var links atomic.Value
	links.Store(testXrayLink)
	panel := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Query().Get("format") {
		case "pxlocal":
			fmt.Fprint(w, `{"version":1,"name":"Synthetic feed","nodes":[]}`)
		case "clash":
			fmt.Fprint(w, testMihomoProfile)
		case "singbox":
			fmt.Fprint(w, testSingboxProfile)
		case "base64":
			fmt.Fprint(w, links.Load())
		}
	}))
	defer panel.Close()
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
	if err := a.importFeed(t.Context(), "subscribe", actionInput{Kind: "flyx", Link: panel.URL}); err != nil {
		t.Fatal(err)
	}
	before := a.cfg.Feeds[0]
	for _, invalid := range []string{"<html>temporary outage</html>", "not base64", base64.StdEncoding.EncodeToString([]byte("invalid")),
		"vless://@192.0.2.1:443", "trojan://user@192.0.2.2:443?type=broken",
		"ss://user@192.0.2.1:443?plugin=shadow-tls", "naive+https://user@192.0.2.1:443", "tuic://user@192.0.2.1:443"} {
		links.Store(invalid)
		err := a.importFeed(t.Context(), "sync", actionInput{ID: before.ID})
		current := a.cfg.Feeds[0]
		if err == nil || !strings.Contains(current.SyncError, "Xray") || current.Base64 != before.Base64 || len(a.xrayNodes(a.cfg)) != 1 {
			t.Fatalf("invalid response replaced valid cache: %v %+v", err, current)
		}
	}
	for _, valid := range []string{"hysteria2://pass@192.0.2.1:443",
		"naive+https://user:pass@edge.example:443", "tuic://00000000-0000-4000-8000-000000000001:pass@edge.example:443",
		"ss://" + base64.RawURLEncoding.EncodeToString([]byte("aes-256-gcm:pass")) + "@192.0.2.1:443?plugin=shadow-tls", ""} {
		links.Store(base64.StdEncoding.EncodeToString([]byte(valid)))
		if err := a.importFeed(t.Context(), "sync", actionInput{ID: before.ID}); err != nil || len(a.xrayNodes(a.cfg)) != 0 || a.cfg.Feeds[0].SyncError != "" {
			t.Fatalf("failed to accept valid feed without Xray nodes: %v", err)
		}
	}
}

func TestAutomaticFeedSync(t *testing.T) {
	var pulls atomic.Int32
	panel := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("format") == "pxlocal" {
			password := pulls.Add(1)
			w.Header().Set("Profile-Update-Interval", "1")
			fmt.Fprintf(w, `{"version":1,"name":"Synthetic feed","nodes":[{"name":"Example node","host":"proxy.example.test","port":443,"username":"example","password":"synthetic-%d"}]}`, password)
		} else {
			switch r.URL.Query().Get("format") {
			case "singbox":
				fmt.Fprint(w, testSingboxProfile)
			case "base64":
				fmt.Fprint(w, testXrayLink)
			default:
				fmt.Fprint(w, testMihomoProfile)
			}
		}
	}))
	defer panel.Close()
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "pxlocal.json")}
	ctx := t.Context()
	if err := a.importFeed(ctx, "subscribe", actionInput{Kind: "flyx", Link: panel.URL}); err != nil {
		t.Fatal(err)
	}
	feed := a.cfg.Feeds[0]
	profile := a.cfg.Profiles[0]
	profile.IP = "192.0.2.5"
	if err := a.action("save-profile", actionInput{Profile: profile}); err != nil {
		t.Fatal(err)
	}
	if err := a.action("custom-rules", actionInput{CustomRules: []CustomRule{{Type: "domain_suffix", Value: "custom.example.test", Action: "proxy", Enabled: true}}}); err != nil {
		t.Fatal(err)
	}
	a.syncDueFeeds(ctx, feed.AttemptedAt.Add(59*time.Minute))
	if pulls.Load() != 1 {
		t.Fatal("synced before the refresh interval")
	}
	a.syncDueFeeds(ctx, feed.AttemptedAt.Add(time.Hour))
	if pulls.Load() != 2 || a.cfg.Profiles[0].Password != "synthetic-2" ||
		a.cfg.Profiles[0].IP != "192.0.2.5" || len(a.cfg.CustomRules) != 1 || a.cfg.CustomRules[0].Value != "custom.example.test" {
		t.Fatal("automatic refresh failed to update nodes or preserve local edits")
	}
	if err := a.action("feed-auto", actionInput{ID: feed.ID, Enabled: false}); err != nil {
		t.Fatal(err)
	}
	a.syncDueFeeds(ctx, time.Now().Add(24*time.Hour))
	if pulls.Load() != 2 {
		t.Fatal("automatically refreshed after disabling sync")
	}
}

func TestMihomoYAMLOverrides(t *testing.T) {
	body := []byte(testMihomoProfile + `
port: 1234
socks-port: 1235
mixed-port: 1236
redir-port: 1237
tproxy-port: 1238
bind-address: "*"
allow-lan: true
mode: direct
external-controller: 0.0.0.0:9090
external-controller-tls: 0.0.0.0:9443
external-controller-unix: ./api.sock
external-controller-pipe: api-pipe
external-ui: ./public
secret: imported-secret
tun: {enable: true}
dns: {enable: true, listen: 0.0.0.0:53}
listeners: [{type: http, listen: 0.0.0.0, port: 1239}]
proxy-providers:
  Example:
    type: http
    url: https://example.test/nodes
    path: ../../config.yaml
`)
	cfg := defaults()
	cfg.Mode = "global"
	result, err := mihomoRuntimeYAML(body, cfg, "127.0.0.1:60123", "synthetic-controller-secret")
	if err != nil {
		t.Fatal(err)
	}
	var values map[string]any
	if err := yaml.Unmarshal(result, &values); err != nil {
		t.Fatal(err)
	}
	for key, want := range map[string]any{"port": cfg.HTTPPort, "socks-port": cfg.SOCKSPort, "bind-address": "127.0.0.1",
		"allow-lan": false, "mode": "global", "external-controller": "127.0.0.1:60123", "secret": "synthetic-controller-secret"} {
		if values[key] != want {
			t.Errorf("%s: got %v, want %v", key, values[key], want)
		}
	}
	for _, field := range []string{"mixed-port", "redir-port", "tproxy-port", "external-controller-tls", "external-controller-unix",
		"external-controller-pipe", "external-ui", "listeners"} {
		if _, ok := values[field]; ok {
			t.Errorf("retained subscription-controlled listener or controller: %s", field)
		}
	}
	if values["tun"].(map[string]any)["enable"] != false || values["dns"].(map[string]any)["enable"] != false ||
		values["dns"].(map[string]any)["listen"] != nil ||
		!strings.Contains(string(result), "MATCH,Sample group") || strings.Contains(string(result), "../../config.yaml") {
		t.Fatalf("invalid generated configuration: %s", result)
	}
	if _, err := readMihomoYAML([]byte(testMihomoProfile + "---\nproxies: []")); err == nil {
		t.Fatal("accepted a second YAML document")
	}
	fileProvider := []byte(testMihomoProfile + "\nrule-providers:\n  local:\n    type: file\n    path: ../../pxlocal.json\n")
	if _, err := mihomoRuntimeYAML(fileProvider, cfg, "127.0.0.1:60123", "secret"); err == nil {
		t.Fatal("accepted a local file provider in imported YAML")
	}
}

func TestMihomoNetworkTakeover(t *testing.T) {
	const controller = "127.0.0.1:60123"
	setTestElevation(t, false)
	cfg := defaults()
	cfg.Engine = "mihomo"
	generate := func() []byte {
		t.Helper()
		body, err := mihomoRuntimeYAML([]byte(testMihomoProfile), cfg, controller, "secret")
		if err != nil {
			t.Fatal(err)
		}
		return body
	}
	baseline := generate()
	cfg.Settings.TUN = true
	if got := generate(); string(got) != string(baseline) {
		t.Fatalf("non-elevated TUN changed desktop config: %s", got)
	}
	setTestElevation(t, true)
	cfg.AllowLAN = true
	body := generate()
	var values struct {
		AllowLAN   bool           `yaml:"allow-lan"`
		Bind       string         `yaml:"bind-address"`
		Controller string         `yaml:"external-controller"`
		TUN        map[string]any `yaml:"tun"`
		DNS        map[string]any `yaml:"dns"`
	}
	if err := yaml.Unmarshal(body, &values); err != nil {
		t.Fatal(err)
	}
	if !values.AllowLAN || values.Bind != "*" || values.Controller != controller {
		t.Fatalf("unexpected listener bindings: %s", body)
	}
	wantTUN := map[string]any{
		"enable": true, "stack": "mixed", "auto-route": true, "auto-detect-interface": true,
		"strict-route": false, "dns-hijack": []any{"any:53", "tcp://any:53"},
	}
	wantDNS := map[string]any{
		"enable": true, "enhanced-mode": "fake-ip", "fake-ip-range": "198.18.0.1/16",
		"fake-ip-filter":     []any{"*.lan", "*.local", "localhost.ptlogin2.qq.com", "+.msftconnecttest.com", "+.msftncsi.com"},
		"default-nameserver": []any{"223.5.5.5", "119.29.29.29", "1.1.1.1"},
		"nameserver":         []any{"https://dns.alidns.com/dns-query", "https://doh.pub/dns-query", "1.1.1.1"},
	}
	if !reflect.DeepEqual(values.TUN, wantTUN) || !reflect.DeepEqual(values.DNS, wantDNS) {
		t.Fatalf("invalid TUN or DNS settings: %s", body)
	}
	if binary := os.Getenv("MIHOMO_TEST_BIN"); binary != "" {
		checkCoreConfig(t, binary, body, "-t", "-f")
	}
}

func TestMihomoControllerAndDiagnostics(t *testing.T) {
	const secret = "controller-secret-for-tests"
	mock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+secret {
			t.Error("controller request missing bearer authorization")
		}
		switch {
		case r.Method == "PATCH" && r.URL.Path == "/configs":
			var value map[string]string
			if json.NewDecoder(r.Body).Decode(&value) != nil || value["mode"] != "global" {
				t.Error("invalid mode patch")
			}
			w.WriteHeader(http.StatusNoContent)
		case r.Method == "GET" && r.URL.Path == "/proxies":
			fmt.Fprint(w, `{"proxies":{"Sample/group":{"type":"Selector","now":"DIRECT","all":["DIRECT","REJECT"],"extra":"controller-secret-for-tests"},"Sample node":{"type":"AnyTLS","history":[{"time":"2025-01-02T03:04:05Z","delay":145},{"delay":0}]}}}`)
		case r.Method == "PUT" && r.URL.EscapedPath() == "/proxies/Sample%2Fgroup":
			var value map[string]string
			if json.NewDecoder(r.Body).Decode(&value) != nil || value["name"] != "REJECT" {
				t.Error("invalid proxy selection")
			}
			w.WriteHeader(http.StatusNoContent)
		case r.Method == "GET" && r.URL.Path == "/proxies/REJECT/delay":
			if r.URL.Query().Get("timeout") != "5000" || r.URL.Query().Get("url") == "" {
				t.Error("missing delay query")
			}
			fmt.Fprint(w, `{"delay":123}`)
		case r.Method == "GET" && r.URL.EscapedPath() == "/group/Sample%2Fgroup/delay":
			fmt.Fprint(w, `{"DIRECT":123,"REJECT":0}`)
		case r.Method == "GET" && r.URL.Path == "/rules":
			fmt.Fprint(w, `{"rules":[{"type":"Match","proxy":"Sample/group"}]}`)
		case r.Method == "GET" && r.URL.Path == "/connections":
			fmt.Fprint(w, `{"connections":[{"chains":["DIRECT","Sample/group"],"metadata":{"host":"visit.example.test"}}]}`)
		default:
			t.Errorf("unexpected controller request %s %s", r.Method, r.URL)
			http.NotFound(w, r)
		}
	}))
	defer mock.Close()
	cfg := defaults()
	cfg.Engine = "mihomo"
	runtime := &mihomoRuntime{controller: newMihomoController(strings.TrimPrefix(mock.URL, "http://"), secret)}
	a := &app{cfg: cfg, run: runtime, path: filepath.Join(t.TempDir(), "pxlocal.json")}
	if err := a.action("mode", actionInput{Mode: "global"}); err != nil {
		t.Fatal(err)
	}

	a.logs.add("ERROR", "visit.example.test", "Controller log "+secret+" https://sub.example.test/token user:password")
	a.logs.add("ERROR", "", "Controller log "+secret+" https://sub.example.test/token user:password")
	handler := a.controlHandler("127.0.0.1:7892", "ui-token", func() {})
	for _, test := range []struct{ method, path, input, want string }{
		{"GET", "mihomo/proxies", "", "Sample/group"},
		{"POST", "mihomo-select", `{"group":"Sample/group","name":"REJECT"}`, "true"},
		{"POST", "mihomo-delay", `{"name":"REJECT"}`, `"delay":123`},
		{"POST", "mihomo-delay", `{"name":"Sample/group","group_test":true}`, `"DIRECT":123`},
		{"GET", "mihomo/rules", "", `"type":"Match"`},
		{"GET", "mihomo/overview", "", `"connections":1`},
		{"GET", "diagnostics", "", "详细信息已隐藏"},
	} {
		request := httptest.NewRequest(test.method, "/api/"+test.path, strings.NewReader(test.input))
		request.Host = "127.0.0.1:7892"
		request.Header.Set("X-PxLocal-Token", "ui-token")
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, request)
		body := w.Body.String()
		if w.Code != http.StatusOK || !strings.Contains(body, test.want) {
			t.Errorf("%s: code %d, body %s", test.path, w.Code, body)
		}
		if test.path == "mihomo/proxies" &&
			!strings.Contains(body, `"Sample node":{"type":"AnyTLS","history":[{"time":"2025-01-02T03:04:05Z","delay":145},{"delay":0}]}`) {
			t.Errorf("proxy delay history was not passed through: %s", body)
		}
		for _, hidden := range []string{secret, "visit.example.test", "sub.example.test", "user:password"} {
			if strings.Contains(body, hidden) {
				t.Errorf("%s leaked %q", test.path, hidden)
			}
		}
	}
}

func TestConnectionsCloseEndpoint(t *testing.T) {
	calls := make(chan string, 10)
	controller := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodDelete || r.Header.Get("Authorization") != "Bearer test-secret" {
			t.Errorf("unexpected controller request: %s %s", r.Method, r.URL)
		}
		calls <- r.URL.EscapedPath()
		if r.URL.Path == "/connections" {
			w.WriteHeader(http.StatusOK)
		} else {
			w.WriteHeader(http.StatusNoContent)
		}
	}))
	defer controller.Close()
	const host, token = "127.0.0.1:9123", "control-token"
	for _, tc := range []struct {
		name, engine, id, path string
		running, authenticated bool
		code                   int
	}{
		{"single Mihomo", "mihomo", "id with?#", "/connections/id%20with%3F%23", true, true, http.StatusOK},
		{"all sing-box", "singbox", "", "/connections", true, true, http.StatusOK},
		{"slash", "mihomo", "a/b", "", true, true, http.StatusBadRequest},
		{"traversal", "mihomo", "a..b", "", true, true, http.StatusBadRequest},
		{"control character", "mihomo", "a\nb", "", true, true, http.StatusBadRequest},
		{"whitespace ID", "mihomo", " ", "", true, true, http.StatusBadRequest},
		{"missing token", "mihomo", "", "", true, false, http.StatusUnauthorized},
		{"stopped", "singbox", "", "", false, true, http.StatusBadRequest},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg := defaults()
			cfg.Engine = tc.engine
			a := &app{cfg: cfg}
			if tc.running {
				a.run = &mihomoRuntime{controller: newMihomoController(controller.Listener.Addr().String(), "test-secret")}
			}
			payload, _ := json.Marshal(map[string]string{"id": tc.id})
			req := httptest.NewRequest(http.MethodPost, "/api/connections-close", strings.NewReader(string(payload)))
			req.Host = host
			if tc.authenticated {
				req.Header.Set("X-PxLocal-Token", token)
			}
			res := httptest.NewRecorder()
			a.controlHandler(host, token, func() {}).ServeHTTP(res, req)
			if res.Code != tc.code {
				t.Errorf("status = %d, want %d: %s", res.Code, tc.code, res.Body.String())
			}
			if !tc.running && !strings.Contains(res.Body.String(), "需要运行中的") {
				t.Errorf("missing stopped-state explanation: %s", res.Body.String())
			}
			select {
			case got := <-calls:
				if got != tc.path {
					t.Errorf("controller path = %q, want %q", got, tc.path)
				}
			default:
				if tc.path != "" {
					t.Errorf("missing controller request for %q", tc.path)
				}
			}
		})
	}
}
