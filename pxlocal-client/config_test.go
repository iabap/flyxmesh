package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestSubscriptionLinkValidationDoesNotEchoSecrets(t *testing.T) {
	for _, value := range []string{
		"https://user:PRIVATE@server.test/", "http://server.test:0/PRIVATE", "https://server.test:65536/PRIVATE",
		"https://server.test:/PRIVATE", "https://server.test/path PRIVATE", "https://server.test/a\\PRIVATE",
		"https://server.test/path\u0085PRIVATE", "https://server.test/path\u00a0PRIVATE",
	} {
		if _, err := subscriptionURL(value); err == nil || strings.Contains(err.Error(), "PRIVATE") {
			t.Fatal("invalid subscription URL should fail without disclosing its contents")
		}
	}
	u, err := subscriptionURL(" http://[::1]:8080/flyx?token=a%2Bb#private ")
	if err != nil || u.String() != "http://[::1]:8080/flyx?token=a%2Bb" {
		t.Fatal("expected a valid IPv6 URL with the original query and no fragment")
	}
}

func TestSubscriptionDenialDoesNotEchoCredentials(t *testing.T) {
	for _, message := range []string{
		"⚠️ 请重新访问 https://server.test/sub/PRIVATE", "⚠️ token=PRIVATE",
		"⚠️ 在线 IP 超限，暂停至 03:45", "⚠️ 该静态 IP 组合已停用，请联系管理员",
	} {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			http.Error(w, message, http.StatusForbidden)
		}))
		_, _, err := pullSubscription(context.Background(), server.URL, "pxlocal", maxYAML)
		server.Close()
		want := message
		if strings.Contains(message, "PRIVATE") {
			want = "订阅拉取失败（HTTP 403）"
		}
		if err == nil || err.Error() != want {
			t.Fatalf("unexpected reason for subscription denial, want %q", want)
		}
	}
}

func TestSubscriptionFailuresExplainWhatToCheck(t *testing.T) {
	for status, hint := range map[int]string{404: "地址", 429: "频繁", 503: "稍后", 504: "超时"} {
		if message := subscriptionStatusMessage(status); !strings.Contains(message, hint) || !strings.Contains(message, "HTTP") {
			t.Fatalf("unclear subscription failure: %s", message)
		}
	}
	for _, timeout := range []bool{false, true} {
		result := subscriptionNetworkError(&net.DNSError{Name: "private.example", IsTimeout: timeout}).Error()
		if strings.Contains(result, "private.example") || !strings.Contains(result, map[bool]string{true: "超时", false: "DNS"}[timeout]) {
			t.Fatalf("network message echoed the request or lost the cause: %s", result)
		}
	}
}

func TestSubscriptionSyncRecordsNodeChangesAndFallback(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
	feed := Feed{ID: uniqueID(), Name: "Test", URL: "https://subscription.example", SyncedAt: time.Now()}
	old := []Profile{{Name: "Tokyo", Host: "tokyo.example", Port: 443}}
	if err := a.saveFeed(feed, feedBodies{}, old, true, false); err != nil {
		t.Fatal(err)
	}
	feed.SyncedAt = feed.SyncedAt.Add(time.Second)
	next := []Profile{
		{Name: "Oslo", Host: "oslo.example", Port: 443},
		{Name: "Oslo", Host: "oslo2.example", Port: 443},
	}
	if err := a.saveFeed(feed, feedBodies{}, next, true, true); err != nil {
		t.Fatal(err)
	}
	saved, _ := a.cfg.feed(feed.ID)
	if saved.SyncNodeChanges == nil || !slices.Equal(saved.SyncNodeChanges.Added, []string{"Oslo"}) ||
		!slices.Equal(saved.SyncNodeChanges.Removed, []string{"Tokyo"}) ||
		!strings.Contains(saved.SyncSummary, "Tokyo → Oslo") {
		t.Fatalf("unexpected sync result: %q, %+v", saved.SyncSummary, saved.SyncNodeChanges)
	}
}

func TestEmbeddedControlPopover(t *testing.T) {
	const host = "127.0.0.1:7892"
	a := &app{cfg: defaults()}
	handler := a.controlHandler(host, "test-token", func() {})
	get := func(path string) *httptest.ResponseRecorder {
		t.Helper()
		w := httptest.NewRecorder()
		request := httptest.NewRequest(http.MethodGet, path, nil)
		request.Host = host
		handler.ServeHTTP(w, request)
		if w.Code != http.StatusOK {
			t.Fatalf("GET %s returned %d: %s", path, w.Code, w.Body)
		}
		return w
	}
	index, popover := get("/"), get("/popover")
	for _, header := range []string{"Cache-Control", "Content-Security-Policy"} {
		if want := index.Header().Get(header); want == "" || popover.Header().Get(header) != want {
			t.Errorf("GET /popover header %s = %q, want %q", header, popover.Header().Get(header), want)
		}
	}
	for path, response := range map[string]*httptest.ResponseRecorder{
		"popover.html": popover, "popover.css": get("/popover.css"), "popover.js": get("/popover.js"),
		"TwemojiCountryFlags.woff2": get("/TwemojiCountryFlags.woff2"),
		"flag-tw.svg":               get("/flag-tw.svg"),
	} {
		embedded, err := webFiles.ReadFile("web/" + path)
		if err != nil || !bytes.Equal(response.Body.Bytes(), embedded) {
			t.Errorf("embedded %s differs from the HTTP response: %v", path, err)
		}
	}
}

func TestNetworkTakeoverConfigAndControl(t *testing.T) {
	path := filepath.Join(t.TempDir(), "pxlocal.json")
	cfg, err := loadConfig(path)
	if err != nil || cfg.AllowLAN || cfg.Settings.TUN {
		t.Fatalf("network takeover must default to off: %+v, %v", cfg, err)
	}
	cfg.Settings.TUN = true
	a := &app{cfg: cfg, path: path}
	quit := false
	const host, token = "127.0.0.1:7892", "test-token"
	handler := a.controlHandler(host, token, func() { quit = true })
	request := func(method, path, body, auth string, code int) *httptest.ResponseRecorder {
		t.Helper()
		r := httptest.NewRequest(method, path, strings.NewReader(body))
		r.Host = host
		r.Header.Set("X-PxLocal-Token", auth)
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		if w.Code != code {
			t.Fatalf("%s %s returned %d: %s", method, path, w.Code, w.Body)
		}
		return w
	}
	request("POST", "/api/relaunch-admin", "{}", "", http.StatusUnauthorized)
	if !windowsIntegration {
		w := request("POST", "/api/relaunch-admin", "{}", token, http.StatusBadRequest)
		want := "管理员提权重启仅支持 Windows"
		if runtime.GOOS == "darwin" {
			want = "请使用终端 sudo 运行以启用 macOS TUN 模式"
		}
		if !strings.Contains(w.Body.String(), want) {
			t.Fatalf("unexpected relaunch error: %s", w.Body)
		}
	}
	if quit {
		t.Fatal("rejected relaunch triggered quit")
	}
	request("POST", "/api/allow-lan", `{"enabled":true}`, token, http.StatusOK)
	saved, err := loadConfig(path)
	if err != nil || !saved.AllowLAN || !saved.Settings.TUN {
		t.Fatalf("network takeover preferences did not persist: %+v, %v", saved, err)
	}
	for _, path := range []string{"/api/state", "/api/status"} {
		w := request("GET", path, "", token, http.StatusOK)
		var value struct {
			LANIPs               []string `json:"lan_ips"`
			Platform             string   `json:"platform"`
			Windows              bool     `json:"windows"`
			SystemProxySupported bool     `json:"system_proxy_supported"`
		}
		if err := json.Unmarshal(w.Body.Bytes(), &value); err != nil || value.LANIPs == nil || !slices.IsSorted(value.LANIPs) {
			t.Fatalf("%s did not return a sorted LAN address array: %s, %v", path, w.Body, err)
		}
		if path == "/api/state" && (value.Platform != runtime.GOOS || value.Windows != windowsIntegration ||
			value.SystemProxySupported != systemProxySupported) {
			t.Fatalf("incorrect platform capabilities: %s", w.Body)
		}
		for _, ip := range value.LANIPs {
			a.logs.add("WARN", ip, ip)
			w := request("GET", "/api/diagnostics", "", token, http.StatusOK)
			if strings.Contains(w.Body.String(), ip) {
				t.Fatal("diagnostics leaked a LAN address")
			}
		}
	}
}

func TestFLYXImportsAndRefresh(t *testing.T) {
	body := `{"version":1,"name":"Test feed","nodes":[{"name":"One","host":"one.example.com","port":443,"sni":"tls.example.com","username":"sample","password":"old"},{"name":"Two","host":"two.example.com","port":8443,"insecure":true}]}`
	sub, err := parseSubscription(strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	cfg := defaults()
	cfg.CustomRules = []CustomRule{
		{ID: "r1", Type: "domain_suffix", Value: "custom.example.com", Action: "proxy", Enabled: true},
		{ID: "r2", Type: "domain", Value: "example.test", Action: "direct", Enabled: true},
	}
	cfg.Profiles = append(cfg.Profiles, Profile{ID: "manual", Source: "manual", Host: "manual.example.com", Port: 443})
	a := &app{cfg: cfg, path: filepath.Join(t.TempDir(), "pxlocal.json")}
	feed := Feed{ID: feedID("url:", "https://panel.example.com/api/v1/open_api/sub/example?format=pxlocal")}
	if err := a.saveFeed(feed, feedBodies{}, sub.Nodes, true, false); err != nil {
		t.Fatal(err)
	}
	cfg = a.cfg
	if len(cfg.Profiles) != 3 || len(cfg.Feeds) != 1 || cfg.Profiles[1].Feed == "" || cfg.Profiles[2].Source != "flyx" || !cfg.Profiles[2].Insecure {
		t.Fatalf("unexpected import: %+v", cfg)
	}
	cfg.Profiles[1].IP = "192.0.2.13"
	a.cfg = cfg
	if err := a.action("select", actionInput{ID: cfg.Profiles[1].ID}); err != nil {
		t.Fatal(err)
	}
	sub.Nodes[0].Password = "new"
	sub.Nodes = sub.Nodes[:1]
	if err := a.saveFeed(feed, feedBodies{}, sub.Nodes, true, true); err != nil {
		t.Fatal(err)
	}
	cfg = a.cfg
	if len(cfg.Profiles) != 2 || cfg.Profiles[0].ID != "manual" || cfg.Profiles[1].ID != cfg.Active ||
		cfg.Profiles[1].Password != "new" || cfg.Profiles[1].IP != "192.0.2.13" || len(cfg.CustomRules) != 2 ||
		cfg.CustomRules[0].Value != "custom.example.com" || cfg.CustomRules[1].Value != "example.test" || len(cfg.Feeds) != 1 {
		t.Fatalf("unexpected refresh: %+v", cfg)
	}
	for range 2 {
		if err := a.action("import-flyx", actionInput{Texts: []string{body}}); err != nil {
			t.Fatal(err)
		}
	}
	if len(a.cfg.Profiles) != 4 || len(a.cfg.Feeds) != 2 {
		t.Fatal("offline import should add one distinct subscription and replace it on reimport")
	}
	for _, body := range []string{`{"version":9,"nodes":[]}`, `{"version":1}`, `{"version":1,"nodes":[{"host":"one.example.com","port":99999}]}`} {
		if _, err := parseSubscription(strings.NewReader(body)); err == nil {
			t.Errorf("accepted invalid subscription %s", body)
		}
	}
	if _, _, err := fetchFLYX(context.Background(), "file:///private-test-token"); err == nil || strings.Contains(err.Error(), "private-test-token") {
		t.Fatalf("wanted a redacted HTTP(S) requirement, got %v", err)
	}
}

func TestEmptyFirstRunAndAtomicEdits(t *testing.T) {
	path := filepath.Join(t.TempDir(), "pxlocal.json")
	c, err := loadConfig(path)
	if err != nil {
		t.Fatal(err)
	}
	if len(c.Profiles) != 0 || len(c.Feeds) != 0 || c.Settings != (Settings{}) {
		t.Fatalf("unexpected first-run state: %+v", c)
	}
	a := &app{cfg: c, path: path}
	before, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	handler := a.controlHandler("127.0.0.1:7892", "test-token", func() {})
	request := httptest.NewRequest("POST", "/api/import-legacy", strings.NewReader("{}"))
	request.Host = "127.0.0.1:7892"
	request.Header.Set("X-PxLocal-Token", "test-token")
	response := httptest.NewRecorder()
	handler.ServeHTTP(response, request)
	if response.Code != http.StatusBadRequest || strings.TrimSpace(response.Body.String()) != "未知操作" {
		t.Fatalf("legacy import response: %d %s", response.Code, response.Body)
	}
	after, _ := os.ReadFile(path)
	if string(before) != string(after) || len(a.cfg.Profiles) != 0 {
		t.Fatal("unknown action changed the configuration")
	}
}

func TestControlProtectionAndDiagnostics(t *testing.T) {
	a := &app{cfg: defaults()}
	a.cfg.Profiles = []Profile{{ID: "p", Username: "example-user", Password: "secret-password", Host: "private-upstream.test", Port: 443}}
	a.cfg.Feeds = []Feed{{URL: "https://sub.test/private-token"}}
	a.logs.add("ERROR", "private-target.test", "上游拒绝 CONNECT（HTTP 407）")
	a.logs.add("DIRECT", "other-target.test", "已直连")
	handler := a.controlHandler("127.0.0.1:7892", "test-token", func() {})
	for _, tc := range []struct {
		host, token string
		code        int
	}{
		{"attacker.test", "test-token", http.StatusForbidden},
		{"127.0.0.1:7892", "", http.StatusUnauthorized},
		{"127.0.0.1:7892", "wrong", http.StatusUnauthorized},
		{"127.0.0.1:7892", "test-token", http.StatusOK},
	} {
		r := httptest.NewRequest("GET", "/api/diagnostics", nil)
		r.Host = tc.host
		r.Header.Set("X-PxLocal-Token", tc.token)
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		if w.Code != tc.code {
			t.Errorf("%s with token %q returned %d", tc.host, tc.token, w.Code)
		}
		if w.Code != http.StatusOK {
			continue
		}
		body := w.Body.String()
		if appName != "FlyxMesh" || !strings.HasPrefix(body, `"FlyxMesh\n`) {
			t.Fatalf("unexpected app name or diagnostic header: %s", body)
		}
		for _, secret := range []string{"private-target.test", "other-target.test", "example-user", "secret-password", "private-token", "private-upstream.test"} {
			if strings.Contains(body, secret) {
				t.Errorf("diagnostics leaked %s", secret)
			}
		}
		if strings.Contains(body, "HTTP 407") || strings.Contains(body, "已直连") || w.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("unexpected diagnostics: %s", body)
		}
	}
}

func TestFetchFLYXSubscription(t *testing.T) {
	panel := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/open_api/sub/synthetic-token" || r.URL.Query().Get("format") != "pxlocal" ||
			r.URL.Query().Get("inbound") != "16" || r.UserAgent() != "PxLocal/1" {
			t.Errorf("incorrect subscription request: %v", r.URL)
		}
		_, _ = w.Write([]byte(`{"version":1,"name":"Example offline","nodes":[]}`))
	}))
	defer panel.Close()
	value, link, err := fetchFLYX(context.Background(), panel.URL+"/api/v1/open_api/sub/synthetic-token?inbound=16#ignore")
	if err != nil || value.Name != "Example offline" || !strings.HasSuffix(link, "?format=pxlocal&inbound=16") {
		t.Fatalf("fetchSubscription: %+v %s %v", value, link, err)
	}
}

func TestCustomDelayURLDraftAndExport(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "pxlocal.json")}
	const signed = "https://probe.example.com/check?token=PRIVATE%2Bdata"
	previous := ""
	save := func(url string) error {
		return a.action("delay-test-url", actionInput{URL: url, PreviousDelayURL: &previous})
	}
	if err := save(signed + "#ignore"); err != nil || a.cfg.DelayTestURL != signed {
		t.Fatal("valid delay URL not saved", err)
	}
	if err := save("https://other.example.com/204"); err == nil || a.cfg.DelayTestURL != signed {
		t.Fatal("stale edit replaced the saved URL")
	}
	redacted, err := json.Marshal(a.exportBackup(false))
	if err != nil || bytes.Contains(redacted, []byte("PRIVATE")) || a.exportBackup(true).Data.DelayTestURL != signed {
		t.Fatal("signed URLs should only be in a full export", err)
	}
	previous = signed
	for _, target := range []string{"https://router.lan/", "https://home.arpa/", "https://device.home.arpa/",
		"https://[100::1]/", "https://probe.example.com/invalid value", "https://probe.example.com/" + strings.Repeat("中", 310)} {
		err := save(target + "PRIVATE")
		if err == nil || strings.Contains(err.Error(), "PRIVATE") || a.cfg.DelayTestURL != signed {
			t.Fatal("invalid address should leave settings intact and not expose the input")
		}
	}
	if err := save(""); err != nil || a.cfg.DelayTestURL != "" {
		t.Fatal("unable to restore default", err)
	}
}

func TestNormalizeProxyBypass(t *testing.T) {
	for _, tc := range []struct {
		name, raw, want string
		invalid         bool
	}{
		{name: "empty"},
		{name: "mixed separators", raw: "  *.corp.internal,10.*;192.168.*\r\nOA.example.com; <local>\n oa.example.com ;10.* ", want: "*.corp.internal;10.*;192.168.*;OA.example.com;<local>"},
		{name: "address patterns", raw: "[2001:db8::1];192.0.2.0/24", want: "[2001:db8::1];192.0.2.0/24"},
		{name: "inner space", raw: "corp .internal", invalid: true},
		{name: "control character", raw: "host\x00.example.com", invalid: true},
		{name: "inner tab", raw: "corp\t.internal", invalid: true},
		{name: "double quote", raw: `"example.com"`, invalid: true},
		{name: "single quote", raw: "'example.com'", invalid: true},
		{name: "oversized", raw: strings.Repeat("x", 4097), invalid: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, err := normalizeProxyBypass(tc.raw)
			if got != tc.want || (err != nil) != tc.invalid {
				t.Errorf("normalizeProxyBypass: got %q, err %v, want %q, invalid %v", got, err, tc.want, tc.invalid)
			}
		})
	}
	if got := windowsProxyOverride("LOCALHOST,127.*;[::1]\n<local>, *.corp.internal;*.CORP.INTERNAL"); got != "localhost;127.*;[::1];<local>;*.corp.internal" {
		t.Errorf("merged Windows overrides: %q", got)
	}
	if got := windowsProxyOverride(`"invalid"`); got != "localhost;127.*;[::1]" {
		t.Errorf("default Windows overrides: %q", got)
	}
}

func TestSaveProxyBypass(t *testing.T) {
	path := filepath.Join(t.TempDir(), "pxlocal.json")
	a := &app{cfg: defaults(), path: path}
	if err := a.action("proxy-bypass", actionInput{Text: " 10.*, oa.example.com;10.* "}); err != nil {
		t.Fatal(err)
	}
	if err := a.action("proxy-bypass", actionInput{Text: "'invalid'"}); err == nil {
		t.Fatal("invalid bypass was accepted")
	}
	cfg, err := loadConfig(path)
	if err != nil || cfg.Settings.ProxyBypass != "10.*;oa.example.com" {
		t.Fatalf("saved bypass = %q, error %v", cfg.Settings.ProxyBypass, err)
	}
}

func TestLocalSettingsRejectStaleDraftsWithoutOverwritingEitherField(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "settings.json")}
	ports := listenerPorts{HTTP: a.cfg.HTTPPort, SOCKS: a.cfg.SOCKSPort}
	previous := a.cfg.Settings.ProxyBypass
	if err := a.action("ports", actionInput{HTTPPort: 18080, SOCKSPort: 19090, PreviousPorts: &ports}); err != nil {
		t.Fatal(err)
	}
	if err := a.action("proxy-bypass", actionInput{Text: "*.EXAMPLE.test;*.example.test", PreviousBypass: &previous}); err != nil {
		t.Fatal(err)
	}
	for action, input := range map[string]actionInput{
		"ports":        {DefaultPorts: true, PreviousPorts: &ports},
		"proxy-bypass": {Text: "", PreviousBypass: &previous},
	} {
		if err := a.action(action, input); err == nil || !strings.Contains(err.Error(), "已变化") {
			t.Fatalf("stale %s accepted: %v", action, err)
		}
	}
	if err := a.action("proxy-bypass", actionInput{Text: "https://not-a-host.example"}); err == nil {
		t.Fatal("a URL cannot be used as a system proxy bypass pattern")
	}
	cfg, err := loadConfig(a.path)
	if err != nil || cfg.HTTPPort != 18080 || cfg.SOCKSPort != 19090 || cfg.Settings.ProxyBypass != "*.EXAMPLE.test" {
		t.Fatalf("saved values changed unexpectedly: %d, %d, %q (%v)", cfg.HTTPPort, cfg.SOCKSPort, cfg.Settings.ProxyBypass, err)
	}
}
