package main

import (
	"encoding/base64"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const sampleOfflineFLYX = `{"version":1,"name":"https://service.invalid?token=private","nodes":[
{"name":"Secret Label","host":"edge.local","port":443,"username":"alice","password":"private","insecure":true},
{"host":"edge.local","port":443,"username":"alice","password":"changed"}]}`

const sampleOfflineMihomo = `proxies:
  - { name: "Secret Label", type: trojan, server: edge.local, port: 443, password: private, skip-cert-verify: true }
proxy-groups:
  - { name: group, type: select, proxies: ["Secret Label"] }
proxy-providers:
  next:
    type: http
    url: "https://service.invalid/?token=private"
rules:
  - MATCH,group
`

func TestOfflineReplacementProtectsFilteredRoutes(t *testing.T) {
	for _, sample := range []struct {
		kind, body, blocked string
		hidden              int
	}{
		{"mihomo", `proxies:
  - { name: "Secret Label", type: socks5, dialer-proxy: Relay }
  - { name: Relay, type: socks5 }
`, "中转", 0},
		{"singbox", `{"outbounds":[{"type":"trojan","tag":"Secret Label","detour":"Relay"},{"type":"socks","tag":"Relay"}]}`, "中转", 0},
		{"flyx", strings.ReplaceAll(sampleOfflineFLYX, "Secret Label", "Relay"), "全部", 1},
		{"xray", "socks5://edge.local:1080#Relay", "全部", 1},
		{"xray", "socks5://edge.local:1080#Relay\nsocks5://edge.local:1081#East", "", 1},
		{"singbox", `{"outbounds":[{"type":"trojan","tag":"Secret Label"},{"type":"socks","tag":"Relay"}]}`, "", 1},
	} {
		cfg := defaults()
		f := Feed{Kind: sample.kind, Name: "West", ID: offlineID(sample.kind, "West"), ExcludeKeywords: []string{"Relay"}}
		cfg.Feeds = []Feed{f}
		a := &app{cfg: cfg, path: filepath.Join(t.TempDir(), "config.json")}
		in := actionInput{Kind: sample.kind, Texts: []string{sample.body}, Name: "West"}
		p := offlineRequest(t, a, "import-preview", in, 200)
		if p.CanReplace != (sample.blocked == "") || !strings.Contains(p.ReplaceBlocked, sample.blocked) || p.ReplaceHidden != sample.hidden || p.CopyName != "West 2" {
			t.Fatalf("unexpected exclusion preview for %s: %+v", sample.kind, p)
		}
		in.Mode, in.Review = "replace", p.Review
		if !p.CanReplace {
			offlineRequest(t, a, "import-"+sample.kind, in, 400)
			in.Mode = "copy"
		}
		offlineRequest(t, a, "import-"+sample.kind, in, 200)
		if len(a.cfg.Feeds[0].ExcludeKeywords) != 1 || !p.CanReplace && (len(a.cfg.Feeds) != 2 || len(a.cfg.Feeds[1].ExcludeKeywords) > 0) {
			t.Fatal("source filters not preserved correctly")
		}
	}
}

func TestOfflineReplacementRollsBackAfterWriteFailure(t *testing.T) {
	dir := t.TempDir()
	a := &app{cfg: defaults(), path: filepath.Join(dir, "config.json")}
	in := actionInput{Kind: "mihomo", Texts: []string{sampleOfflineMihomo}, Mode: "create"}
	in.Review = offlineRequest(t, a, "import-preview", in, 200).Review
	offlineRequest(t, a, "import-mihomo", in, 200)
	old := a.cfg.Feeds[0]
	oldPath := a.cachePath(old.ID, old.YAML, ".yaml")
	in.Texts = []string{sampleOfflineMihomo + "# next\n"}
	in.Mode = "replace"
	in.Review = offlineRequest(t, a, "import-preview", in, 200).Review
	// Occupy the future config destination with a directory. The new cache
	// file should be unwound even though its write succeeds before the config.
	a.path = filepath.Join(dir, "blocked")
	if err := os.Mkdir(a.path, 0700); err != nil {
		t.Fatal(err)
	}
	offlineRequest(t, a, "import-mihomo", in, 400)
	if a.cfg.Feeds[0].YAML != old.YAML || !profileExists(oldPath) || profileExists(a.cachePath(old.ID, feedID("profile:", in.Texts[0]), ".yaml")) {
		t.Fatal("failed import affected old file or left a new profile behind")
	}
}

func offlineRequest(t *testing.T, a *app, path string, in actionInput, want int) offlinePreview {
	t.Helper()
	body, err := json.Marshal(in)
	if err != nil {
		t.Fatal(err)
	}
	response := desktopControlRequest(a, http.MethodPost, "/api/"+path, string(body))
	raw := response.Body.String()
	if response.Code != want {
		t.Fatalf("%s returned %d: %.200s", path, response.Code, raw)
	}
	for _, hidden := range []string{"Secret Label", "private", "alice", "edge.local", "service.invalid", "token="} {
		if strings.Contains(raw, hidden) {
			t.Errorf("%s exposed private data", path)
		}
	}
	var p offlinePreview
	if path == "import-preview" && want == http.StatusOK {
		if err := json.Unmarshal(response.Body.Bytes(), &p); err != nil || p.Review == "" {
			t.Fatalf("preview: %v", err)
		}
	}
	return p
}

func TestOfflinePreviewIsLocalAndRedacted(t *testing.T) {
	dir := t.TempDir()
	a := &app{cfg: defaults(), path: filepath.Join(dir, "config.json")}
	for _, test := range []struct {
		kind, text                                      string
		nodes, groups, rules, remote, skipped, insecure int
	}{
		{"flyx", sampleOfflineFLYX, 1, 0, 0, 0, 1, 1},
		{"mihomo", sampleOfflineMihomo, 1, 1, 1, 1, 0, 1},
		{"singbox", `{"outbounds":[{"type":"selector","tag":"group"},{"type":"direct","tag":"direct"},{"type":"trojan","tag":"Secret Label","tls":{"insecure":true}}],"route":{"rules":[{},{}],"rule_set":[{"type":"remote","url":"https://service.invalid/?token=private"}]}}`, 1, 1, 2, 1, 0, 1},
		{"xray", base64.StdEncoding.EncodeToString([]byte("socks5://edge.local:1080#Secret\nbad\nsocks5://edge.local:1080#Secret\n")), 1, 0, 0, 0, 2, 0},
	} {
		in := actionInput{Kind: test.kind, Texts: []string{test.text}}
		p := offlineRequest(t, a, "import-preview", in, 200)
		if p.Nodes != test.nodes || p.Groups != test.groups || p.Rules != test.rules || p.Remote != test.remote || p.Skipped != test.skipped || p.Insecure != test.insecure || p.CanActivate != (test.kind == "flyx") || p.ActivateDefault != p.CanActivate {
			t.Errorf("%s: %+v", test.kind, p)
		}
		offlineRequest(t, a, "import-"+test.kind, in, 400)
	}
	for _, in := range []actionInput{
		{Kind: "flyx", Texts: []string{sampleOfflineFLYX}, Name: "token=private"},
		{Kind: "flyx", Texts: []string{sampleOfflineFLYX}, Name: "path/child"},
		{Kind: "flyx", Texts: []string{`{"version":1,"nodes":[]}`}},
		{Kind: "mihomo", Texts: []string{"private: ["}},
		{Kind: "singbox", Texts: []string{`{"outbounds":[{"tls":{"certificate_path":"private"}}]}`}},
		{Kind: "xray", Texts: []string{"https://service.invalid/?token=private"}},
		{Kind: "xray", Texts: []string{"socks5://edge.local:1080#West\nhttps://service.invalid/sub"}},
		{Kind: "xray", Texts: []string{base64.StdEncoding.EncodeToString([]byte("socks5://edge.local:1080#West\nhttps://service.invalid/?%74oken=private"))}},
		{Kind: "xray", Texts: []string{"a", "b"}},
		{Kind: "other", Texts: []string{sampleOfflineFLYX}},
	} {
		offlineRequest(t, a, "import-preview", in, 400)
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 0 || len(a.cfg.Feeds) != 0 || len(a.cfg.Profiles) != 0 || a.revision != 0 {
		t.Fatal("preview changed application state")
	}
}

func TestOfflineReviewPreservesManualSourceAndChecksReplace(t *testing.T) {
	cfg := defaults()
	cfg.Profiles = []Profile{{ID: "manual", Name: "Manual", Host: "manual.local", Port: 443}}
	cfg.Active = "manual"
	cfg.migrateSources("")
	a := &app{cfg: cfg, path: filepath.Join(t.TempDir(), "config.json")}
	in := actionInput{Kind: "flyx", Texts: []string{sampleOfflineFLYX}}
	p := offlineRequest(t, a, "import-preview", in, 200)
	if p.Name != "FLYX" || p.ActivateDefault || !p.CanActivate {
		t.Fatalf("unsafe defaults: %+v", p)
	}
	in.Mode, in.Review = "create", p.Review
	offlineRequest(t, a, "import-flyx", in, 200)
	if a.cfg.Active != "manual" || a.cfg.ActiveFeedID != "" || len(a.cfg.Profiles) != 2 {
		t.Fatal("manual node displaced")
	}
	original := a.cfg.Feeds[0]
	in.Name = "Other"
	p = offlineRequest(t, a, "import-preview", in, 200)
	if !p.Duplicate {
		t.Fatal("missed identical profiles under another name")
	}
	in.Review = p.Review
	offlineRequest(t, a, "import-flyx", in, 400)
	in.Name = ""
	in.Texts = []string{strings.Replace(sampleOfflineFLYX, `"password":"private"`, `"password":"rotated"`, 1)}
	p = offlineRequest(t, a, "import-preview", in, 200)
	if !p.CanReplace || p.CopyName != "FLYX 2" || p.PreviousNodes != 1 || p.Duplicate {
		t.Fatalf("conflict: %+v", p)
	}
	in.Review = p.Review
	offlineRequest(t, a, "import-flyx", in, 400)
	in.Mode, in.Activate = "copy", true
	offlineRequest(t, a, "import-flyx", in, 200)
	if a.cfg.Feeds[1].Name != "FLYX 2" || a.cfg.ActiveFeedID != a.cfg.Feeds[1].ID || a.cfg.Profiles[1].Password != "private" {
		t.Fatal("copy overwrote original or did not activate")
	}
	in.Mode = "replace"
	offlineRequest(t, a, "import-flyx", in, 400)
	in.Texts = []string{strings.Replace(in.Texts[0], "rotated", "next", 1)}
	p = offlineRequest(t, a, "import-preview", in, 200)
	if p.CopyName != "FLYX 3" {
		t.Fatalf("suffix conflict: %+v", p)
	}
	in.Review = p.Review
	offlineRequest(t, a, "import-flyx", in, 200)
	if a.cfg.ActiveFeedID != original.ID || len(a.cfg.Feeds) != 2 || a.cfg.Profiles[2].Password != "next" {
		t.Fatal("replace did not update the selected feed")
	}
}

func TestOfflineReviewRejectsChangedDraftAndStaleSave(t *testing.T) {
	dir := t.TempDir()
	a := &app{cfg: defaults(), path: filepath.Join(dir, "config.json")}
	in := actionInput{Kind: "mihomo", Name: "West", Texts: []string{sampleOfflineMihomo}, Mode: "create"}
	p := offlineRequest(t, a, "import-preview", in, 200)
	in.Review = p.Review
	in.Name = "East"
	offlineRequest(t, a, "import-mihomo", in, 400)
	in.Name = "West"
	in.Texts = []string{sampleOfflineMihomo + "# changed"}
	offlineRequest(t, a, "import-mihomo", in, 400)
	in.Texts = []string{sampleOfflineMihomo}
	in.Activate = true
	offlineRequest(t, a, "import-mihomo", in, 400)
	in.Activate = false
	d, _, err := a.reviewOffline(in.Kind, in)
	if err != nil {
		t.Fatal(err)
	}
	d.bodies.offline = &offlineApproval{state: d.state}
	a.revision++
	if err := a.saveFeed(d.feed, d.bodies, nil, false, false); err != offlineChanged {
		t.Fatalf("stale save: %v", err)
	}
	offlineRequest(t, a, "import-mihomo", in, 400)
	if entries, _ := os.ReadDir(dir); len(entries) != 0 {
		t.Fatal("stale confirmation created files")
	}
	in.Review = offlineRequest(t, a, "import-preview", in, 200).Review
	offlineRequest(t, a, "import-mihomo", in, 200)
	if a.cfg.ActiveFeedID != "" {
		t.Fatal("incompatible engine activated")
	}
	if p := offlineRequest(t, a, "import-preview", in, 200); !p.Duplicate || p.PreviousNodes != 1 || !p.PreviousPartial {
		t.Fatalf("unchanged offline file not recognized: %+v", p)
	}
}
