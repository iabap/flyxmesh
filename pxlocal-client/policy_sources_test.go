package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
)

const dynamicClashProfile = `
proxies:
  - {name: US Seattle, type: socks5, server: 192.0.2.10, port: 1080}
  - {name: JP Tokyo, type: socks5, server: 192.0.2.11, port: 1080}
  - {name: jp backup, type: socks5, server: 192.0.2.12, port: 1080}
  - {name: US Quic, type: hy2, server: 192.0.2.13, port: 443}
  - {name: US Secure, type: http, tls: true, server: 192.0.2.14, port: 443}
  - {name: DE Frankfurt, type: socks5, server: 192.0.2.15, port: 1080}
proxy-groups:
  - {name: Secondary, type: select, proxies: [DIRECT]}
  - {name: 代理, type: select, include-all: true, proxies: [DIRECT, US Seattle, DIRECT]}
  - name: AI 机场
    type: select
    include-all-proxies: "YES"
    proxies: [DE Frankfurt]
    filter: "^(?i)us` + "`" + `^JP` + "`" + `["
    exclude-filter: "BACKUP"
    exclude-type: " HYSTERIA2 | HTTPS "
  - {name: Malformed, type: select, include-all: true, filter: '(?<=US)', exclude-filter: '['}
  - {name: Static, type: select, include-all-proxies: false, proxies: [JP Tokyo, JP Tokyo], filter: '^US'}
rules:
  - DOMAIN,ai.example.test,AI 机场
  - MATCH,代理
`

func TestDynamicClashPolicyGroups(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
	names := []string{"US Seattle", "JP Tokyo", "jp backup", "US Quic", "US Secure", "DE Frankfurt"}
	var links strings.Builder
	for i, name := range names {
		fmt.Fprintf(&links, "socks5://192.0.2.%d:1080#%s\n", 10+i, name)
	}
	feed := Feed{ID: uniqueID(), Name: "Dynamic"}
	if err := a.saveFeed(feed, feedBodies{yaml: []byte(dynamicClashProfile), base64: []byte(links.String())}, nil, false, false); err != nil {
		t.Fatal(err)
	}
	want := map[string][]string{
		"代理":        append([]string{"DIRECT"}, names...),
		"AI 机场":     {"DE Frankfurt", "US Seattle", "JP Tokyo"},
		"Malformed": names,
		"Static":    {"JP Tokyo"},
	}
	for _, engine := range []string{"mihomo", "singbox", "xray"} {
		t.Run(engine, func(t *testing.T) {
			cfg := a.cfg
			cfg.Engine = engine
			var members func(string) []string
			if engine == "xray" {
				active, policy, _, _ := a.xrayRuleConfig(cfg)
				if active.ID == "" || policy.main != "代理" {
					t.Fatalf("active node or primary selector missing: %+v, %q", active, policy.main)
				}
				members = func(group string) []string { return policy.proxies[group].All }
			} else {
				proxies, err := a.offlineClashProxies(cfg)
				if err != nil {
					t.Fatal(err)
				}
				members = func(group string) []string { return proxies[group].All }
			}
			for group, expected := range want {
				if got := members(group); !slices.Equal(got, expected) {
					t.Errorf("%s members = %v, want %v", group, got, expected)
				}
			}
		})
	}
}

func TestFavoriteNodeIsolationAndPersistence(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
	for _, name := range []string{"A", "B"} {
		if err := a.action("save-profile", actionInput{Profile: Profile{Name: name, Host: "proxy.example.test", Port: 443}}); err != nil {
			t.Fatal(err)
		}
	}
	source := ""
	input := actionInput{ID: a.cfg.Profiles[1].ID, FeedID: &source, Engine: "https", Enabled: true}
	toggle := func() {
		t.Helper()
		if err := a.action("favorite-node", input); err != nil {
			t.Fatal(err)
		}
	}
	active, revision := a.cfg.Active, a.siteRevision
	before := a.cfg
	toggle()
	toggle()
	if a.cfg.Active != active || a.siteRevision != revision || len(before.SourceStates[""].Favorites) != 0 {
		t.Fatal("favoriting changed routing or an earlier snapshot")
	}
	if err := a.action("select", actionInput{ID: input.ID}); err != nil {
		t.Fatal(err)
	}
	saved, err := loadConfig(a.path)
	if err != nil || !slices.Equal(saved.SourceStates[""].Favorites["https"], []string{input.ID}) {
		t.Fatalf("favorite lost or duplicated after selection: %v, %v", saved.SourceStates, err)
	}
	for _, bad := range []actionInput{
		{ID: input.ID, Engine: "https"},
		{ID: input.ID, FeedID: &source, Engine: "xray"},
		{ID: "absent", FeedID: &source, Engine: "https", Enabled: true},
	} {
		if err := a.action("favorite-node", bad); err == nil {
			t.Fatalf("invalid request accepted: %+v", bad)
		}
	}
	input.Enabled = false
	before = a.cfg
	path := a.path
	a.path = t.TempDir()
	if err := a.action("favorite-node", input); err == nil || len(a.cfg.SourceStates[""].Favorites["https"]) != 1 {
		t.Fatal("failed save changed favorites")
	}
	a.path = path
	toggle()
	if len(a.cfg.SourceStates[""].Favorites) != 0 || len(before.SourceStates[""].Favorites["https"]) != 1 {
		t.Fatal("removing a favorite mutated the original list or left a stale key")
	}
	input.Enabled = true
	toggle()
	if err := a.action("delete-profile", input); err != nil || len(a.cfg.SourceStates[""].Favorites) != 0 {
		t.Fatalf("profile deletion did not clear its favorite: %v", err)
	}
}

func TestFavoriteOfflinePolicyNode(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
	feed := Feed{ID: uniqueID(), Name: "A"}
	if err := a.saveFeed(feed, feedBodies{yaml: []byte(dynamicClashProfile)}, nil, true, false); err != nil {
		t.Fatal(err)
	}
	a.cfg.Engine = "mihomo"
	input := actionInput{ID: "JP Tokyo", Engine: "mihomo", FeedID: &feed.ID, Enabled: true}
	if err := a.action("favorite-node", input); err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"Secondary", "DIRECT", "absent"} {
		input.ID = id
		if err := a.action("favorite-node", input); err == nil {
			t.Errorf("non-node %q accepted", id)
		}
	}
	source := ""
	input.FeedID = &source
	input.ID = "US Seattle"
	if err := a.action("favorite-node", input); err == nil {
		t.Fatal("request for old source accepted")
	}
	a.cfg.switchSource("")
	a.cfg.switchSource(feed.ID)
	state := a.cfg.SourceStates[feed.ID]
	if !slices.Equal(state.Favorites["mihomo"], []string{"JP Tokyo"}) ||
		len(state.Favorites["singbox"]) != 0 || len(a.cfg.SourceStates[""].Favorites) != 0 {
		t.Fatalf("favorite not scoped: %+v", a.cfg.SourceStates)
	}
}

func TestSubscriptionSourceMemory(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
	first, second := uniqueID(), uniqueID()
	yaml := []byte("proxy-groups: [{name: 代理, type: select, proxies: [DIRECT, REJECT]}]\nrules: ['MATCH,代理']")
	links := []byte(testXrayLink)
	for _, id := range []string{first, second} {
		profiles := []Profile{
			{Name: "first", Host: "first.example.test", Port: 443},
			{Name: "second", Host: "second.example.test", Port: 443},
		}
		if err := a.saveFeed(Feed{ID: id, Name: id}, feedBodies{yaml: yaml, base64: links}, profiles, true, false); err != nil {
			t.Fatal(err)
		}
	}
	action := func(name string, input actionInput) {
		t.Helper()
		if err := a.action(name, input); err != nil {
			t.Fatal(err)
		}
	}
	if a.cfg.ActiveFeedID != first {
		t.Fatalf("later import switched sources: %v", a.cfg.ActiveFeedID)
	}
	action("save-profile", actionInput{Profile: Profile{Name: "Manual", Host: "manual.example.test", Port: 443}})
	firstNode, secondNode := a.cfg.Profiles[1].ID, a.cfg.Profiles[3].ID
	action("select", actionInput{ID: firstNode})
	action("select", actionInput{ID: secondNode})
	a.cfg.Engine = "mihomo"
	setGroup := func(member string) {
		t.Helper()
		if _, err := a.mihomoAction(t.Context(), "mihomo-select", actionInput{Group: "代理", Name: member}); err != nil {
			t.Fatal(err)
		}
	}
	setGroup("DIRECT")
	action("active-feed", actionInput{ID: first})
	setGroup("REJECT")
	action("active-feed", actionInput{ID: second})
	if got, err := loadConfig(a.path); err != nil || got.Active != secondNode ||
		got.SourceStates[first].ActiveNode != firstNode || got.SourceStates[first].GroupSelections["代理"] != "REJECT" ||
		got.SourceStates[second].GroupSelections["代理"] != "DIRECT" {
		t.Fatalf("source states were not saved: %+v, %v", got.SourceStates, err)
	}
	action("active-feed", actionInput{ID: first})
	if a.cfg.Active != firstNode || len(a.xrayNodes(a.cfg)) != 1 || a.xrayNodes(a.cfg)[0].Feed != first {
		t.Fatalf("source switch did not restore the node or isolate Xray nodes: %+v", a.cfg)
	}
	proxies, err := a.offlineClashProxies(a.cfg)
	if err != nil || proxies["代理"].Now != "REJECT" {
		t.Fatalf("source switch did not restore the group: %+v, %v", proxies, err)
	}
	action("active-feed", actionInput{})
	saved, err := loadConfig(a.path)
	if err != nil || saved.ActiveFeedID != "" || saved.Active != a.cfg.Profiles[4].ID ||
		saved.clashFeed("mihomo").ID != "" || len(a.xrayNodes(saved)) != 0 {
		t.Fatalf("manual source borrowed an inactive subscription: %+v, %v", saved, err)
	}
	if _, ok := a.activeRuleFeed(saved); ok {
		t.Fatal("manual source borrowed subscription rules")
	}
	action("delete-feed", actionInput{ID: first})
	if _, exists := a.cfg.SourceStates[first]; exists {
		t.Fatal("deleted source retained its selections")
	}
}

func TestLegacySubscriptionSourceMigration(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
	first := Feed{ID: uniqueID(), Name: "First"}
	second := Feed{ID: uniqueID(), Name: "Second"}
	bodies := feedBodies{base64: []byte(testXrayLink)}
	for _, f := range []Feed{first, second} {
		if err := a.saveFeed(f, bodies, []Profile{{Host: f.Name + ".example.test", Port: 443}}, true, false); err != nil {
			t.Fatal(err)
		}
	}
	second, _ = a.cfg.feed(second.ID)
	legacyXray := a.readXrayNodes(second)[0].ID
	for _, engine := range []string{"https", "xray"} {
		t.Run(engine, func(t *testing.T) {
			legacy := a.cfg
			legacy.Engine, legacy.Active, legacy.XrayActive = engine, a.cfg.Profiles[1].ID, legacyXray
			legacy.XrayGroups = map[string]string{"代理": "DIRECT"}
			legacy.ActiveFeedID, legacy.SourceStates = "", nil
			if err := writeJSON(a.path, legacy); err != nil {
				t.Fatal(err)
			}
			cfg, err := loadConfig(a.path)
			state := cfg.SourceStates[second.ID]
			if err != nil || cfg.ActiveFeedID != second.ID || state.ActiveNode != legacy.Active ||
				state.XrayActive != legacyXray || state.GroupSelections["代理"] != "DIRECT" {
				t.Fatalf("legacy selection not attached to the active node's feed: %+v, %v", cfg, err)
			}
		})
	}
}

func TestStoppedGroupSelectionsReachRuntime(t *testing.T) {
	for _, engine := range []string{"mihomo", "singbox", "xray"} {
		t.Run(engine, func(t *testing.T) {
			a := xrayGroupFixture(t, "proxy-groups: [{name: 代理, type: select, proxies: [DIRECT, REJECT, West]}]\nrules: ['MATCH,代理']")
			selected := a.cfg.Feeds[1]
			a.cfg.ActiveFeedID = selected.ID
			singbox := []byte(`{"outbounds":[{"type":"selector","tag":"代理","outbounds":["DIRECT","REJECT"],"default":"DIRECT"},{"type":"direct","tag":"DIRECT"},{"type":"block","tag":"REJECT"}]}`)
			if err := a.saveFeed(selected, feedBodies{singbox: singbox}, nil, false, false); err != nil {
				t.Fatal(err)
			}
			a.cfg.Engine = engine
			handler := a.controlHandler("localhost", "test-token", func() {})
			request := func(method, path, body string) *httptest.ResponseRecorder {
				t.Helper()
				r := httptest.NewRequest(method, "/api/"+path, strings.NewReader(body))
				r.Host = "localhost"
				r.Header.Set("X-PxLocal-Token", "test-token")
				w := httptest.NewRecorder()
				handler.ServeHTTP(w, r)
				return w
			}
			action := "mihomo-select"
			if engine == "xray" {
				action = "xray-group-select"
			}
			input := `{"group":"代理","name":"REJECT"}`
			if w := request("POST", action, input); w.Code != http.StatusOK {
				t.Fatalf("stopped selection failed: %d %s", w.Code, w.Body.String())
			}
			w := request("GET", "state", "")
			if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), `"now":"REJECT"`) ||
				!strings.Contains(w.Body.String(), `"group_selections":{"代理":"REJECT"}`) {
				t.Fatalf("stopped state did not return the selection: %d %s", w.Code, w.Body.String())
			}
			saved, err := loadConfig(a.path)
			if err != nil || saved.XrayGroups["代理"] != "REJECT" {
				t.Fatalf("selection lost on reload: %+v, %v", saved, err)
			}
			switch engine {
			case "xray":
				node, policy, compiled, _ := a.xrayRuleConfig(saved)
				body, err := buildXrayRuntimeJSON(saved, compiled, node, "", newXrayRouting(saved, policy, compiled))
				routes := decodeXrayRuntime(t, body, err).Routing.Rules
				if got := routes[len(routes)-1].OutboundTag; got != "reject" {
					t.Fatalf("runtime routes to %q, want reject", got)
				}
			case "singbox":
				body, err := singboxRuntimeJSON(singbox, saved, "127.0.0.1:9090", "secret")
				if err != nil || !strings.Contains(string(body), `"default": "REJECT"`) {
					t.Fatalf("runtime did not compile the saved selector default: %s, %v", body, err)
				}
			case "mihomo":
				var applied atomic.Bool
				mock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					switch r.Method {
					case "GET":
						sendJSON(w, map[string]any{"proxies": map[string]mihomoProxy{"代理": {Type: "Selector", Now: "DIRECT", All: []string{"DIRECT", "REJECT"}}}})
					case "PUT":
						var data map[string]string
						if r.URL.Path != "/proxies/代理" || json.NewDecoder(r.Body).Decode(&data) != nil || data["name"] != "REJECT" {
							t.Errorf("unexpected startup selection: %s %v", r.URL.Path, data)
						}
						applied.Store(true)
						w.WriteHeader(http.StatusNoContent)
					}
				}))
				defer mock.Close()
				controller := newMihomoController(strings.TrimPrefix(mock.URL, "http://"), "")
				if err := controller.restoreSelections(t.Context(), saved.XrayGroups); err != nil {
					t.Fatal(err)
				}
				if !applied.Load() {
					t.Fatal("startup did not PUT the remembered selection")
				}
			}
		})
	}
}
