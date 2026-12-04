package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLegacyConfigMigration(t *testing.T) {
	cfg := defaults()
	for _, input := range []string{
		`{"upstream_host":"Upstream.Example.com","upstream_port":8443,"upstream_ip":"192.0.2.14","sni":"tls.example.com","username":"example-user","password":"example-pass","insecure_skip_verify":true}`,
		`{"proxy_text":"*.example.com","direct_text":"localhost"}`,
		`{"mode":"global","system_proxy":true,"env_vars":true}`,
	} {
		if err := cfg.migrateLegacy(input); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := cfg.validate(); err != nil {
		t.Fatal(err)
	}
	p := cfg.Profiles[0]
	if p.Host != "upstream.example.com" || p.Port != 8443 || p.IP != "192.0.2.14" || p.SNI != "tls.example.com" ||
		p.Username != "example-user" || p.Password != "example-pass" || !p.Insecure || p.Source != "legacy" || cfg.Active != p.ID {
		t.Fatalf("bad migration: %+v", p)
	}
	if cfg.Rules != (RuleText{Proxy: "*.example.com", Direct: "localhost"}) || cfg.Mode != "global" ||
		!cfg.Settings.SystemProxy || !cfg.Settings.EnvVars {
		t.Fatalf("rules/settings not migrated: %+v", cfg)
	}

	// Verify actual PxLocal v1 config.json schema (`upstream` + `listen` + `socks` + `ui`)
	// and string `upstream_port` compatibility.
	v1 := defaults()
	for _, input := range []string{
		`{"listen":"127.0.0.1:17892","socks":"127.0.0.1:17893","ui":"127.0.0.1:17890","upstream":"v1.example.com:2083","username":"v1-user","password":"v1-password"}`,
		`{"upstream_host":"strport.example.com","upstream_port":"8443","username":"u2","password":"p2"}`,
	} {
		if err := v1.migrateLegacy(input); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := v1.validate(); err != nil {
		t.Fatal(err)
	}
	if v1.Engine != "https" || len(v1.Profiles) != 2 || v1.HTTPPort != 17892 || v1.SOCKSPort != 17893 ||
		v1.Profiles[0].Host != "v1.example.com" || v1.Profiles[0].Port != 2083 ||
		v1.Profiles[0].Username != "v1-user" || v1.Profiles[0].Password != "v1-password" ||
		v1.Profiles[1].Host != "strport.example.com" || v1.Profiles[1].Port != 8443 {
		t.Fatalf("bad v1 schema migration: %+v", v1)
	}
}

func TestFLYXImportsAndRefresh(t *testing.T) {
	body := `{"version":1,"name":"Test feed","nodes":[{"name":"One","host":"one.example.com","port":443,"sni":"tls.example.com","username":"sample","password":"old"},{"name":"Two","host":"two.example.com","port":8443,"insecure":true}]}`
	sub, err := parseSubscription(strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	cfg := defaults()
	cfg.Rules = RuleText{Proxy: "*.custom.example.com", Direct: "example.test"}
	cfg.Profiles = append(cfg.Profiles, Profile{ID: "manual", Source: "manual", Host: "manual.example.com", Port: 443})
	a := &app{cfg: cfg, path: filepath.Join(t.TempDir(), "pxlocal.json")}
	feed := Feed{ID: feedID("url:", "https://panel.example.com/api/v1/open_api/sub/example?format=pxlocal")}
	if err := a.saveFeed(feed, nil, sub.Nodes, true, false); err != nil {
		t.Fatal(err)
	}
	cfg = a.cfg
	if len(cfg.Profiles) != 3 || len(cfg.Feeds) != 1 || cfg.Profiles[1].Feed == "" || cfg.Profiles[2].Source != "flyx" || !cfg.Profiles[2].Insecure {
		t.Fatalf("unexpected import: %+v", cfg)
	}
	cfg.Profiles[1].IP = "192.0.2.13"
	cfg.Active = cfg.Profiles[1].ID
	sub.Nodes[0].Password = "new"
	sub.Nodes = sub.Nodes[:1]
	a.cfg = cfg
	if err := a.saveFeed(feed, nil, sub.Nodes, true, true); err != nil {
		t.Fatal(err)
	}
	cfg = a.cfg
	if len(cfg.Profiles) != 2 || cfg.Profiles[0].ID != "manual" || cfg.Profiles[1].ID != cfg.Active ||
		cfg.Profiles[1].Password != "new" || cfg.Profiles[1].IP != "192.0.2.13" || cfg.Rules.Proxy != "*.custom.example.com" ||
		cfg.Rules.Direct != "example.test" || len(cfg.Feeds) != 1 {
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
	if err := a.action("import-legacy", actionInput{Texts: []string{
		`{"upstream_host":"test.example.com","upstream_port":443}`, `{"mode":"bogus"}`,
	}}); err == nil {
		t.Fatal("accepted invalid legacy settings")
	}
	after, _ := os.ReadFile(path)
	if string(before) != string(after) || len(a.cfg.Profiles) != 0 {
		t.Fatal("failed multi-file import partially persisted")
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
		for _, secret := range []string{"private-target.test", "other-target.test", "example-user", "secret-password", "private-token", "private-upstream.test"} {
			if strings.Contains(body, secret) {
				t.Errorf("diagnostics leaked %s", secret)
			}
		}
		if !strings.Contains(body, "HTTP 407") || !strings.Contains(body, "[目标已隐藏]") || w.Header().Get("Cache-Control") != "no-store" {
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
