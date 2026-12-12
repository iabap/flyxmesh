package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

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
		Config   Config         `json:"config"`
		Filtered map[string]int `json:"filtered_nodes"`
	}
	if response.Code != http.StatusOK || json.Unmarshal(response.Body.Bytes(), &state) != nil ||
		len(state.Config.Profiles) != 1 || state.Filtered[feed.ID] != 1 {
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
