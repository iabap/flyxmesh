package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
)

func TestNodeListPreferenceIsLocalAndDoesNotAffectEngine(t *testing.T) {
	cfg := defaults()
	cfg.Profiles = []Profile{{ID: "first", Host: "edge.example.test", Port: 443}}
	cfg.Active = "first"
	if err := cfg.validate(); err != nil {
		t.Fatal(err)
	}
	a := &app{cfg: cfg, path: filepath.Join(t.TempDir(), "settings.json")}
	a.failoverProbeCancel = func() { t.Error("layout change cancelled a failover probe") }
	for _, enabled := range []bool{true, false} {
		payload, _ := json.Marshal(actionInput{Enabled: enabled})
		response := desktopControlRequest(a, http.MethodPost, "/api/node-list", string(payload))
		if response.Code != 200 {
			t.Fatal(response.Body.String())
		}
		if a.revision != 0 {
			t.Fatal("layout change invalidated the current route")
		}
		saved, err := loadConfig(a.path)
		if err != nil || saved.NodeList != enabled || a.cfg.NodeList != enabled || saved.Active != cfg.Active || !slices.Equal(cfg.Profiles, saved.Profiles) {
			t.Fatal("node preference affected saved profiles")
		}
		for _, engine := range []string{"https", "mihomo", "singbox", "xray"} {
			old, next := cfg, a.cfg
			old.Engine, next.Engine = engine, engine
			if a.engineNeedsRestart(old, next) {
				t.Errorf("layout change would restart %s", engine)
			}
		}
	}
	a.path = t.TempDir()
	if err := a.setNodeList(true); err == nil || a.cfg.NodeList {
		t.Fatal("failed layout save updated in-memory state")
	}
}

func TestStaleProfileActionsAndEmptyFeedCannotRemoveNodes(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json"), revision: 7}
	feed := Feed{ID: uniqueID(), Name: "Example", URL: "https://feeds.example/sub"}
	manual := Profile{ID: uniqueID(), Name: "Manual", Host: "m.example", Port: 443, Source: "manual", Protocol: "https"}
	node := Profile{ID: uniqueID(), Name: "Tokyo", Host: "a.example", Port: 443, Feed: feed.ID, Source: "flyx", Protocol: "https"}
	a.cfg.Profiles, a.cfg.Feeds = []Profile{manual, node}, []Feed{feed}
	stale := a.revision - 1
	for _, action := range []string{"save-profile", "delete-profile", "copy-profile", "delete-feed"} {
		input := actionInput{ID: node.ID, Profile: node, PreviousRevision: &stale}
		if action == "delete-feed" {
			input.ID = feed.ID
		}
		if err := a.action(action, input); err == nil {
			t.Fatalf("%s applied after an intervening change", action)
		}
	}
	for _, id := range []string{"", uniqueID()} {
		if err := a.action("delete-feed", actionInput{ID: id}); err == nil {
			t.Fatal("accepted missing subscription")
		}
	}
	changed := feed
	changed.URL += "?version=new"
	a.cfg.Feeds[0] = changed
	if err := a.saveFeed(feed, feedBodies{source: &feed}, nil, true, true); err == nil {
		t.Fatal("stale response replaced a different subscription")
	}
	if _, err := os.Stat(a.path); !os.IsNotExist(err) || a.revision != 7 || !slices.Equal(a.cfg.Profiles, []Profile{manual, node}) {
		t.Fatal("rejected action changed the stored configuration")
	}
	revision := a.revision
	draft := node
	draft.Host, draft.SNI = "replacement.example", "upstream.example"
	input := actionInput{ID: node.ID, Profile: draft, PreviousRevision: &revision}
	if err := a.action("copy-profile", input); err != nil {
		t.Fatal(err)
	}
	if len(a.cfg.Profiles) != 3 || a.cfg.Profiles[1] != node {
		t.Fatal("creating a copy modified the original")
	}
	p := a.cfg.Profiles[2]
	if p.ID == node.ID || p.Name != "Tokyo · 副本" || p.Feed != "" || p.Host != draft.Host || p.SNI != draft.SNI || p.Source != "manual" {
		t.Fatal("manual copy did not use the user's draft")
	}
}

func TestVisibleProfilesAppliesEachSourcesFiltersOnce(t *testing.T) {
	cfg := defaults()
	cfg.Feeds = []Feed{
		{ID: "a", ExcludeKeywords: []string{"/^slow/", "direct"}},
		{ID: "b", ExcludeKeywords: []string{"快"}},
	}
	cfg.Profiles = []Profile{
		{ID: "1", Feed: "a", Name: "Slow 1"}, {ID: "2", Feed: "b", Name: "Slow 2"},
		{ID: "3", Feed: "a", Name: "DIRECT"}, {ID: "4", Feed: "b", Name: "快线"},
		{ID: "5", Feed: "a", Name: "快线"}, {ID: "6", Name: "Slow 1"},
	}
	original := slices.Clone(cfg.Profiles)
	rows, counts := cfg.visibleProfiles()
	want := []Profile{original[1], original[2], original[4], original[5]}
	if !slices.Equal(rows, want) || counts["a"] != 1 || counts["b"] != 1 ||
		len(counts) != 2 || !slices.Equal(original, cfg.Profiles) {
		t.Fatalf("visible=%v, counts=%v", rows, counts)
	}
}

const filterMihomoFixture = `
proxies:
  - {name: Traffic quota, type: socks5, server: 192.0.2.10, port: 1080}
  - {name: Real exit, type: socks5, server: 192.0.2.11, port: 1080}
proxy-groups:
  - {name: Proxy, type: select, proxies: [Traffic quota, Traffic fallback, DIRECT, REJECT, REJECT-DROP, COMPATIBLE, PASS]}
  - {name: Traffic fallback, type: fallback, proxies: [Traffic quota]}
  - {name: Dynamic, type: select, include-all-proxies: true}
rules:
  - DOMAIN-SUFFIX,Ads.Example.com,REJECT
  - DOMAIN,proxy.example.com,Traffic quota
  - MATCH,Proxy
`

const filterSingboxFixture = `{
  "outbounds": [
    {"type":"selector","tag":"Proxy","outbounds":["Traffic quota","Traffic fallback","Real exit"],"default":"Traffic quota"},
    {"type":"urltest","tag":"Traffic fallback","outbounds":["Traffic quota"],"interrupt_exist_connections":true},
    {"type":"socks","tag":"Traffic quota","server":"192.0.2.10","server_port":1080},
    {"type":"socks","tag":"Real exit","server":"192.0.2.11","server_port":1080}
  ],
  "route":{"final":"Traffic quota","rules":[
    {"domain_suffix":["Ads.Example.com","other.example.com"],"outbound":"Traffic quota"},
    {"domain":["drop.example.com"],"action":"reject"},
    {"domain":["drop.example.com"],"port":[443],"outbound":"Real exit"},
    {"ip_cidr":["2001:db8::1/32","203.0.113.0/24"],"outbound":"Real exit"},
    {"process_name":"app.exe","outbound":"Real exit"},
    {"type":"logical","mode":"and","rules":[{"domain":"drop.example.com"},{"network":"tcp"}],"outbound":"Real exit"}
  ]}
}`

func TestEngineOptionsRequireTheActiveSourceAndNativeCache(t *testing.T) {
	a := &app{path: filepath.Join(t.TempDir(), "settings.json")}
	f := Feed{ID: uniqueID(), Name: "active", YAML: uniqueID(), Singbox: uniqueID()}
	c := defaults()
	c.ActiveFeedID, c.Feeds = f.ID, []Feed{f}
	c.Profiles = []Profile{{Feed: uniqueID()}, {Feed: ""}}
	file := a.cachePath(f.ID, f.YAML, ".yaml")
	for _, dir := range []string{a.coreDir(), filepath.Dir(file)} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(file, []byte(filterMihomoFixture), 0600); err != nil {
		t.Fatal(err)
	}
	core := "mihomo"
	if runtime.GOOS == "windows" {
		core += ".exe"
	}
	if err := os.WriteFile(filepath.Join(a.coreDir(), core), []byte("fixture"), 0600); err != nil {
		t.Fatal(err)
	}
	got := a.engineOptions(c, []xrayNode{{ID: "a"}})
	if len(got) != 4 || got["https"] != (engineOption{Installed: true}) ||
		got["mihomo"] != (engineOption{Installed: true, Configured: true}) ||
		got["singbox"] != (engineOption{}) || got["xray"] != (engineOption{Configured: true, Nodes: 1}) {
		t.Fatalf("unavailable cache, core, or other feed matched: %+v", got)
	}
	c.ActiveFeedID, c.SourceStates = "", map[string]sourceState{}
	got = a.engineOptions(c, nil)
	if !got["https"].Configured || got["https"].Nodes != 1 || got["mihomo"].Configured {
		t.Errorf("manual source reused a feed: %+v", got)
	}
}

func TestDesktopFeedFilterActionAndSync(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
	feed := Feed{ID: uniqueID(), Name: "Filtered", Kind: "mihomo", URL: "https://feed.example.com/sub"}
	bodies := feedBodies{yaml: []byte(filterMihomoFixture), singbox: []byte(filterSingboxFixture),
		base64: []byte("socks5://192.0.2.10:1080#Traffic%20quota\nsocks5://192.0.2.11:1080#Real%20exit")}
	profiles := []Profile{{Name: "Traffic quota", Host: "quota.example.com", Port: 443}, {Name: "Real exit", Host: "exit.example.com", Port: 443}}
	if err := a.saveFeed(feed, bodies, profiles, true, false); err != nil {
		t.Fatal(err)
	}
	cfg, _ := a.routing()
	oldHTTPS, oldXray := cfg.Active, a.xrayNodes(cfg)[0].ID
	if err := a.action("xray-select", actionInput{ID: oldXray}); err != nil {
		t.Fatal(err)
	}
	if err := a.action("feed-filter", actionInput{ID: feed.ID, Text: "/[/"}); err == nil || !strings.Contains(err.Error(), "正则表达式无效") {
		t.Fatalf("invalid regexp: %v", err)
	}
	patterns := " TRAFFIC, /foo{1,2}/ \n 到期,TRAFFIC"
	body, _ := json.Marshal(actionInput{Action: "feed-filter", ID: feed.ID, Text: patterns})
	response := desktopControlRequest(a, http.MethodPost, "/api/action", string(body))
	if response.Code != http.StatusOK {
		t.Fatalf("filter action: %d %s", response.Code, response.Body)
	}
	cfg, _ = a.routing()
	filtered, _ := cfg.feed(feed.ID)
	if !slices.Equal(filtered.ExcludeKeywords, []string{"TRAFFIC", "/foo{1,2}/", "到期"}) {
		t.Fatalf("patterns = %v", filtered.ExcludeKeywords)
	}
	nodes := a.xrayNodes(cfg)
	if cfg.Active == oldHTTPS || cfg.Active != cfg.Profiles[1].ID || len(nodes) != 1 ||
		cfg.XrayActive == oldXray || cfg.XrayActive != nodes[0].ID || len(cfg.Profiles) != 2 {
		t.Fatalf("selection and raw nodes: active=%s xray=%s nodes=%v", cfg.Active, cfg.XrayActive, nodes)
	}
	if a.action("select", actionInput{ID: oldHTTPS}) == nil || a.action("xray-select", actionInput{ID: oldXray}) == nil {
		t.Fatal("filtered node was selectable")
	}
	if err := a.saveFeed(feed, bodies, profiles, true, true); err != nil {
		t.Fatal(err)
	}
	saved, _ := a.routing()
	current, _ := saved.feed(feed.ID)
	if !slices.Equal(current.ExcludeKeywords, filtered.ExcludeKeywords) {
		t.Fatalf("sync replaced filter: %v", current.ExcludeKeywords)
	}
	raw, err := os.ReadFile(a.cachePath(current.ID, current.YAML, ".yaml"))
	if err != nil || string(raw) != filterMihomoFixture {
		t.Fatalf("cached subscription changed: %v", err)
	}
	response = desktopControlRequest(a, http.MethodGet, "/api/state", "")
	var state struct {
		Config   Config                  `json:"config"`
		Filtered map[string]int          `json:"filtered_nodes"`
		Options  map[string]engineOption `json:"engine_options"`
	}
	if response.Code != http.StatusOK || json.Unmarshal(response.Body.Bytes(), &state) != nil ||
		len(state.Config.Profiles) != 1 || state.Filtered[feed.ID] != 1 ||
		state.Options["https"].Nodes != 1 || state.Options["xray"].Nodes != 1 ||
		!state.Options["mihomo"].Configured || !state.Options["singbox"].Configured {
		t.Fatalf("filtered state: %d %+v", response.Code, state)
	}
	if err := a.action("feed-filter", actionInput{ID: feed.ID, Texts: []string{}}); err != nil {
		t.Fatal(err)
	}
	cleared, _ := a.routing()
	if len(a.xrayNodes(cleared)) != 2 || a.filteredNodeCounts(cleared)[feed.ID] != 0 {
		t.Fatal("clearing filter did not reveal original nodes")
	}
}

func TestDesktopFilterPreviewIsLocalAndCountsUnfilteredNames(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
	feed := Feed{ID: uniqueID(), Name: "Source", Kind: "mihomo", URL: "https://feed.example.com/sub?token=secret"}
	bodies := feedBodies{yaml: []byte(filterMihomoFixture), singbox: []byte(filterSingboxFixture),
		base64: []byte("socks5://192.0.2.10:1080#Traffic%20quota\nsocks5://192.0.2.11:1080#Extra")}
	profiles := []Profile{{Name: "Traffic quota", Host: "example.com", Port: 443}, {Name: "Real exit", Host: "exit.example.com", Port: 443}}
	if err := a.saveFeed(feed, bodies, profiles, true, false); err != nil {
		t.Fatal(err)
	}
	if err := a.action("feed-filter", actionInput{ID: feed.ID, Text: "Extra"}); err != nil {
		t.Fatal(err)
	}
	before, _ := json.Marshal(a.cfg)
	stale := desktopControlRequest(a, http.MethodPost, "/api/feed-filter",
		`{"id":"`+feed.ID+`","text":"new","previous_keywords":[]}`)
	if stale.Code == http.StatusOK || !strings.Contains(stale.Body.String(), "已变更") {
		t.Fatalf("stale editor: %d %s", stale.Code, stale.Body)
	}
	body, _ := json.Marshal(actionInput{ID: feed.ID, Text: "traffic， /foo{1,2}/,traffic"})
	w := desktopControlRequest(a, http.MethodPost, "/api/feeds/filter-preview", string(body))
	var result feedFilterPreview
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &result) != nil {
		t.Fatalf("preview %d %s", w.Code, w.Body)
	}
	if result.Total != 3 || result.Hidden != 1 || result.Restored != 1 || result.Selected != "Traffic quota" ||
		result.Blocked != "" || result.Partial || !slices.Equal(result.HiddenExamples, []string{"Traffic quota"}) ||
		!slices.Equal(result.RestoredExamples, []string{"Extra"}) || !slices.Equal(result.Keywords, []string{"traffic", "/foo{1,2}/"}) {
		t.Fatalf("unexpected preview: %+v", result)
	}
	if strings.Contains(w.Body.String(), "secret") || strings.Contains(w.Body.String(), "example.com") {
		t.Fatalf("exposed source or connection detail: %s", w.Body)
	}
	for _, input := range []actionInput{{ID: "missing"}, {ID: feed.ID, Text: "/[/"}} {
		body, _ = json.Marshal(input)
		if w := desktopControlRequest(a, http.MethodPost, "/api/feeds/filter-preview", string(body)); w.Code != http.StatusBadRequest {
			t.Fatalf("expected invalid preview to fail: %d %s", w.Code, w.Body)
		}
	}
	after, _ := json.Marshal(a.cfg)
	if string(before) != string(after) {
		t.Fatal("preview changed saved config")
	}
	// Hidden nodes still count in raw sync changes, even for Xray-only profiles.
	if names := a.subscriptionNodeNames(a.cfg, feed.ID); !names["Extra"] || len(names) != 3 {
		t.Fatalf("inconsistent unfiltered names: %v", names)
	}
}

func TestFilterPreviewCapsExamplesAndIsolatesSources(t *testing.T) {
	cfg := defaults()
	cfg.Feeds = []Feed{{ID: "target"}, {ID: "other"}}
	cfg.ActiveFeedID, cfg.Active = "other", "saved"
	for _, name := range []string{"G", "A", "B", "F", "C", "E", "D", "DIRECT"} {
		cfg.Profiles = append(cfg.Profiles, Profile{Name: name, Feed: "target"})
	}
	cfg.Profiles = append(cfg.Profiles, Profile{ID: "saved", Name: "extra", Feed: "other"})
	a := &app{cfg: cfg}
	result, err := a.previewFeedFilter("target", "/.*/")
	if err != nil || result.Total != 7 || result.Hidden != 7 || result.Selected != "" ||
		!slices.Equal(result.HiddenExamples, []string{"A", "B", "C", "D", "E"}) {
		t.Fatalf("preview %+v, %v", result, err)
	}
}

func TestDesktopFilteredEngineConfigs(t *testing.T) {
	cfg := defaults()
	cfg.Engine, cfg.ActiveFeedID, cfg.InterruptOnSwitch = "mihomo", "feed", true
	cfg.Feeds = []Feed{{ID: "feed", YAML: "yaml", Singbox: "json", ExcludeKeywords: []string{"/traffic/i", "traffic", "DIRECT", "REJECT", "COMPATIBLE", "PASS"}}}
	cfg.CustomRules = []CustomRule{
		{Type: "domain", Value: "selected.example.com", Action: "proxy", Target: " Real exit ", Enabled: true},
		{Type: "domain", Value: "missing.example.com", Action: "proxy", Target: "Traffic quota", Enabled: true},
	}
	cfg.DisabledFeedRules = []string{"DOMAIN-SUFFIX,ADS.Example.com", "DOMAIN,drop.example.com", "IP-CIDR6,2001:db8::/32", "PROCESS-NAME,app.exe"}
	generated, err := mihomoRuntimeYAML([]byte(filterMihomoFixture), cfg, "", "")
	if err != nil {
		t.Fatal(err)
	}
	mihomo, err := readMihomoYAML(generated)
	if err != nil {
		t.Fatal(err)
	}
	if names := namedEntries(mihomo, "name", "proxies", "proxy-groups"); names["Traffic quota"] || !names["Traffic fallback"] {
		t.Fatalf("Mihomo nodes: %v", names)
	}
	groups := mihomo["proxy-groups"].([]any)
	main := clashGroupMembers(groups[0].(map[string]any), clashProxies(mihomo))
	if !slices.Equal(main, []string{"Traffic fallback", "DIRECT", "REJECT", "REJECT-DROP", "COMPATIBLE", "PASS"}) {
		t.Fatalf("protected group members: %v", main)
	}
	if members := clashGroupMembers(groups[1].(map[string]any), clashProxies(mihomo)); !slices.Equal(members, []string{"DIRECT"}) {
		t.Fatalf("Mihomo fallback: %v", members)
	}
	if rules := singboxStringList(mihomo["rules"]); !slices.Equal(rules, []string{
		"DOMAIN,selected.example.com,Real exit", "DOMAIN,missing.example.com,Proxy", "DOMAIN,proxy.example.com,Proxy", "MATCH,Proxy",
	}) {
		t.Fatalf("Mihomo rules: %v", rules)
	}

	cfg.Engine = "singbox"
	generated, err = singboxRuntimeJSON([]byte(filterSingboxFixture), cfg, "", "")
	if err != nil {
		t.Fatal(err)
	}
	singbox, err := readSingboxJSON(generated)
	if err != nil {
		t.Fatal(err)
	}
	outbounds := singbox["outbounds"].([]any)
	selector, urltest := outbounds[0].(map[string]any), outbounds[1].(map[string]any)
	if !slices.Equal(singboxStringList(selector["outbounds"]), []string{"Traffic fallback", "Real exit"}) ||
		selector["default"] != nil || selector["interrupt_exist_connections"] != true ||
		urltest["interrupt_exist_connections"] != true || !slices.Equal(singboxStringList(urltest["outbounds"]), []string{"DIRECT"}) ||
		!namedEntries(singbox, "tag", "outbounds")["DIRECT"] {
		t.Fatalf("filtered sing-box outbounds: %s", generated)
	}
	rules := singbox["route"].(map[string]any)["rules"].([]any)
	if len(rules) != 9 || rules[5].(map[string]any)["outbound"] != "Real exit" || rules[6].(map[string]any)["outbound"] != "Proxy" {
		t.Fatalf("sing-box custom targets and rule count: %s", generated)
	}
	if first := rules[7].(map[string]any); first["outbound"] != "Proxy" ||
		!slices.Equal(singboxStringList(first["domain_suffix"]), []string{"other.example.com"}) {
		t.Fatalf("partially disabled rule: %#v", first)
	}
	// Neither the domain+port row nor the logical AND may match on the
	// remaining condition alone after its domain was disabled.
	if ip := rules[8].(map[string]any); !slices.Equal(singboxStringList(ip["ip_cidr"]), []string{"203.0.113.0/24"}) {
		t.Fatalf("CIDR filter: %#v", ip)
	}
	cfg.InterruptOnSwitch = false
	generated, err = singboxRuntimeJSON([]byte(filterSingboxFixture), cfg, "", "")
	if err != nil || strings.Contains(string(generated), "interrupt_exist_connections") {
		t.Fatalf("disabled switch leaked imported setting: %v %s", err, generated)
	}
}

func TestSingboxConditionOverrides(t *testing.T) {
	input := []byte(`{"outbounds":[{"type":"direct","tag":"dst"}],"route":{"rules":[
		{"domain":["sample.example"],"port":[443],"action":"reject"},
		{"port":[80],"action":"reject"},
		{"type":"logical","mode":"or","rules":[{"domain":"sample.example"},{"network":"tcp"}],"action":"reject"},
		{"port":[80],"action":"reject"},
		{"domain":["sample.example","other.example"],"invert":true,"action":"reject"},
		{"type":"logical","mode":"or","invert":true,"rules":[{"domain":"sample.example"},{"network":"udp"}],"action":"reject"}
	],"final":"dst"}}`)
	views := parseSingboxFeedRules(input)
	if len(views) != 8 || views[1].Key == "" || views[1].Key == views[2].Key || views[1].Key == views[3].Key {
		t.Fatalf("unexpected compound keys: %+v", views)
	}
	cfg := defaults()
	cfg.Engine, cfg.DisabledFeedRules = "singbox", []string{views[0].Key, views[1].Key}
	body, err := singboxRuntimeJSON(input, cfg, "", "")
	if err != nil {
		t.Fatal(err)
	}
	config, err := readSingboxJSON(body)
	if err != nil {
		t.Fatal(err)
	}
	rows := config["route"].(map[string]any)["rules"].([]any)[5:]
	if len(rows) != 2 || rows[1].(map[string]any)["port"] == nil {
		t.Fatalf("unexpected conditions: %s", body)
	}
	if children := rows[0].(map[string]any)["rules"].([]any); len(children) != 1 || children[0].(map[string]any)["network"] != "tcp" {
		t.Fatalf("unexpected OR branches: %v", children)
	}
	if bin := os.Getenv("SINGBOX_TEST_BIN"); bin != "" {
		checkCoreConfig(t, bin, body, "check", "-c")
	}
}

func TestMigrateLegacySingboxRuleKey(t *testing.T) {
	body := []byte(`{"outbounds":[{"type":"direct","tag":"dst"}],"route":{"rules":[
		{"port":[80],"action":"reject"},
		{"type":"logical","mode":"or","rules":[{"network":"tcp"}],"action":"reject"},
		{"type":"logical","mode":"or","rules":[{"network":"udp"}],"action":"reject"}
	]}}`)
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "px.json")}
	feed := Feed{ID: uniqueID(), Name: "Test", Kind: "singbox", DisabledFeedRules: []string{"RULE,复合条件"}}
	if err := a.saveFeed(feed, feedBodies{singbox: body}, nil, false, false); err != nil {
		t.Fatal(err)
	}
	rows := parseSingboxFeedRules(body)
	check := func(want []bool) {
		t.Helper()
		views := setFeedRuleFlags(rows, a.cfg, a.cfg.Feeds[0])
		for i, disabled := range want {
			if views[i].Disabled != disabled {
				t.Fatalf("row %d: %+v, want disabled=%v", i, views[i], disabled)
			}
		}
	}
	check([]bool{false, true, true})
	if err := a.action("toggle-feed-rule", actionInput{ID: rows[1].Key, Enabled: true}); err != nil {
		t.Fatal(err)
	}
	check([]bool{false, false, true})
}

func TestRejectFilteredRelayBeforeSaving(t *testing.T) {
	for _, engine := range []string{"mihomo", "singbox"} {
		t.Run(engine, func(t *testing.T) {
			a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
			feed := Feed{ID: uniqueID(), Name: "Chain", Kind: engine}
			var bodies feedBodies
			if engine == "mihomo" {
				bodies.yaml = []byte(`proxies:
  - {name: Exit, type: socks5, server: 192.0.2.1, port: 1080, dialer-proxy: Relay}
  - {name: Relay, type: socks5, server: 192.0.2.2, port: 1080}
  - {name: Other, type: socks5, server: 192.0.2.3, port: 1080}
`)
			} else {
				bodies.singbox = []byte(`{"outbounds":[{"type":"socks","tag":"Exit","server":"192.0.2.1","server_port":1080,"detour":"Relay"},{"type":"socks","tag":"Relay","server":"192.0.2.2","server_port":1080},{"type":"socks","tag":"Other","server":"192.0.2.3","server_port":1080}]}`)
			}
			if err := a.saveFeed(feed, bodies, nil, false, false); err != nil {
				t.Fatal(err)
			}
			if result, err := a.previewFeedFilter(feed.ID, "Relay"); err != nil || !strings.Contains(result.Blocked, "Relay") || result.Hidden != 1 {
				t.Fatalf("inconsistent relay preview: %+v / %v", result, err)
			}
			if err := a.action("feed-filter", actionInput{ID: feed.ID, Text: "Relay"}); err == nil || !strings.Contains(err.Error(), "Relay") {
				t.Fatalf("unsafe filter accepted: %v", err)
			}
			if len(a.cfg.Feeds[0].ExcludeKeywords) != 0 {
				t.Fatal("rejected filter persisted")
			}
			if err := a.action("feed-filter", actionInput{ID: feed.ID, Text: "Relay,Exit"}); err != nil {
				t.Fatal(err)
			}
		})
	}
	for _, engine := range []string{"mihomo", "singbox"} {
		cfg := defaults()
		cfg.Engine, cfg.ActiveFeedID = engine, "feed"
		cfg.Feeds = []Feed{{ID: "feed", YAML: "x", Singbox: "y", ExcludeKeywords: []string{"quota"}}}
		var err error
		if engine == "mihomo" {
			_, err = mihomoRuntimeYAML([]byte(strings.Replace(filterMihomoFixture, "name: Real exit,", "name: Real exit, dialer-proxy: Traffic fallback,", 1)), cfg, "", "")
		} else {
			_, err = singboxRuntimeJSON([]byte(strings.Replace(filterSingboxFixture, `"tag":"Real exit"`, `"tag":"Real exit","detour":"Traffic fallback"`, 1)), cfg, "", "")
		}
		if err == nil || !strings.Contains(err.Error(), "Traffic fallback") {
			t.Fatalf("%s accepted an emptied relay group: %v", engine, err)
		}
	}
}

func TestRestoreLegacyRuleIsScopedToSelectedFeedAndEngine(t *testing.T) {
	const key = "DOMAIN,ads.example.com"
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
	for _, name := range []string{"One", "Two"} {
		feed := Feed{ID: uniqueID(), Name: name, URL: "https://feed.example.com/" + name, Kind: "mihomo"}
		if err := a.saveFeed(feed, feedBodies{yaml: []byte(filterMihomoFixture)}, nil, false, false); err != nil {
			t.Fatal(err)
		}
	}
	a.cfg.DisabledFeedRules = []string{key}
	selected := a.cfg.ActiveFeedID
	input := actionInput{ID: key, Enabled: true, FeedID: &selected, Engine: "missing"}
	if err := a.action("toggle-feed-rule", input); err == nil {
		t.Fatal("accepted stale engine")
	}
	previous := "previous"
	input.Engine, input.FeedID = a.cfg.Engine, &previous
	if err := a.action("toggle-feed-rule", input); err == nil {
		t.Fatal("accepted stale source")
	}
	input.FeedID = &selected
	if err := a.action("toggle-feed-rule", input); err != nil {
		t.Fatal(err)
	}
	for _, feed := range a.cfg.Feeds {
		if disabled := a.cfg.disabledRulesFor(feed)[key]; disabled != (feed.ID != selected) {
			t.Fatalf("unexpected state for %s: disabled=%v", feed.Name, disabled)
		}
	}
}

func TestFeedRuleOverridesAndBackup(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
	feed := Feed{ID: uniqueID(), Name: "Test", URL: "https://feed.example.com/overrides", Kind: "mihomo"}
	profiles := []Profile{{Name: "Default", Host: "primary.example.com", Port: 443}, {Name: "Real exit", Host: "exit.example.com", Port: 443}}
	if err := a.saveFeed(feed, feedBodies{yaml: []byte(filterMihomoFixture)}, profiles, true, false); err != nil {
		t.Fatal(err)
	}
	for _, item := range []struct {
		name  string
		input actionInput
	}{
		{"interrupt-on-switch", actionInput{Enabled: true}},
		{"feed-filter", actionInput{ID: feed.ID, Texts: []string{"quota"}}},
		{"toggle-feed-rule", actionInput{ID: "domain-suffix,*.ADS.Example.com."}},
		{"custom-rules", actionInput{CustomRules: []CustomRule{
			{Type: "domain_suffix", Value: "ads.example.com", Action: "proxy", Target: " Real exit ", Enabled: true},
			{Type: "domain", Value: "missing.example.com", Action: "proxy", Target: "Missing", Enabled: true},
		}}},
	} {
		if err := a.action(item.name, item.input); err != nil {
			t.Fatal(err)
		}
	}
	view, err := a.feedRulesView(t.Context())
	if err != nil || len(view.Rules) != 3 || !view.Rules[0].Disabled || !view.Rules[0].Overridden ||
		view.Rules[0].Key != "DOMAIN-SUFFIX,ads.example.com" {
		t.Fatalf("original rule view: %+v, %v", view, err)
	}
	cfg, compiled := a.routing()
	if len(compiled.feed) != 1 {
		t.Fatalf("disabled rule in effective routing: %v", compiled.feed)
	}
	for host, want := range map[string]string{"ads.example.com": "Real exit", "missing.example.com": "Default"} {
		decision := compiled.decision("rule", host, nil)
		if selected, _ := cfg.routeProfile(decision); selected.Name != want {
			t.Fatalf("%s routes to %q, want %q", host, selected.Name, want)
		}
	}
	data := a.exportBackup(true)
	restored := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "restored.json")}
	if _, err := restored.importBackup(data); err != nil {
		t.Fatal(err)
	}
	copied, _ := restored.routing()
	if !copied.InterruptOnSwitch || !slices.Equal(copied.DisabledFeedRules, cfg.DisabledFeedRules) ||
		!slices.Equal(copied.Feeds[0].DisabledFeedRules, []string{"DOMAIN-SUFFIX,ads.example.com"}) ||
		!slices.Equal(copied.Feeds[0].ExcludeKeywords, []string{"quota"}) || copied.CustomRules[0].Target != "Real exit" {
		t.Fatalf("backup round trip: %+v", copied)
	}
	if cfg.disabledRulesFor(Feed{ID: "other"})["DOMAIN-SUFFIX,ads.example.com"] {
		t.Fatal("rule was also disabled in another subscription")
	}
	w := desktopControlRequest(a, http.MethodPost, "/api/toggle-feed-rule", `{"id":"DOMAIN-SUFFIX,ads.example.com","enabled":true}`)
	if w.Code != http.StatusOK {
		t.Fatalf("restore rule: %d %s", w.Code, w.Body)
	}
	view, _ = a.feedRulesView(t.Context())
	_, compiled = a.routing()
	if view.Rules[0].Disabled || !view.Rules[0].Overridden || len(compiled.feed) != 2 {
		t.Fatalf("restored feed rule: %+v", view.Rules[0])
	}
	for _, target := range []string{"bad,target", "bad\n", strings.Repeat("组", 129)} {
		rule := CustomRule{Type: "domain", Value: "example.com", Action: "proxy", Target: target}
		if rule.normalize() == nil {
			t.Errorf("accepted invalid target %q", target)
		}
		rule.Action = "reject"
		if err := rule.normalize(); err != nil || rule.Target != "" {
			t.Fatalf("non-proxy rule retained target: %+v %v", rule, err)
		}
	}
}

func TestXrayCustomRuleRoutesToNamedNode(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
	feed := Feed{ID: uniqueID(), Name: "Xray", Kind: "xray"}
	links := []byte("socks5://192.0.2.11:1080#Primary\nsocks5://192.0.2.12:1080#Alternate")
	if err := a.saveFeed(feed, feedBodies{base64: links}, nil, false, false); err != nil {
		t.Fatal(err)
	}
	cfg, _ := a.routing()
	cfg.Engine, cfg.RuleFallback = "xray", "proxy"
	cfg.CustomRules = []CustomRule{
		{Type: "domain", Value: "example.com", Action: "proxy", Target: "Alternate", Enabled: true},
		{Type: "domain", Value: "missing.example.com", Action: "proxy", Target: "Absent", Enabled: true},
	}
	node, policy, compiled, _ := a.xrayRuleConfig(cfg)
	routing := newXrayRouting(cfg, policy, compiled)
	for i, name := range []string{"Alternate", "Primary"} {
		target := routing.ruleTarget(compiled.custom[i])
		if target.node.Name != name || !slices.ContainsFunc(routing.outbounds, func(outbound map[string]any) bool { return outbound["tag"] == target.tag }) {
			t.Fatalf("rule %d routed to %+v", i, target)
		}
	}
	if _, err := buildXrayRuntimeJSON(cfg, compiled, node, "", routing); err != nil {
		t.Fatal(err)
	}
	cfg.Mode, cfg.XrayActive = "rule", node.ID
	next := cfg
	next.Feeds = slices.Clone(cfg.Feeds)
	changed := strings.Replace(string(links), "192.0.2.12", "192.0.2.42", 1)
	next.Feeds[0].Base64 = feedID("profile:", changed)
	if err := os.WriteFile(a.cachePath(feed.ID, next.Feeds[0].Base64, ".txt"), []byte(changed), 0600); err != nil {
		t.Fatal(err)
	}
	if !a.engineNeedsRestart(cfg, next) {
		t.Fatal("a referenced alternate changed without reloading Xray")
	}
	cfg.CustomRules, next.CustomRules = nil, nil
	if a.engineNeedsRestart(cfg, next) {
		t.Fatal("unreferenced alternate should not force a reload")
	}
}

func desktopControlRequest(a *app, method, path, payload string) *httptest.ResponseRecorder {
	request := httptest.NewRequest(method, path, strings.NewReader(payload))
	request.Host = "localhost"
	request.Header.Set("X-PxLocal-Token", "token")
	response := httptest.NewRecorder()
	a.controlHandler("localhost", "token", func() {}).ServeHTTP(response, request)
	return response
}
