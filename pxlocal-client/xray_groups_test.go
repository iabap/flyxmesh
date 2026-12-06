package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

const testXrayGroupsYAML = `
proxies: []
proxy-groups:
  - {name: Auxiliary, type: select, proxies: [East]}
  - {name: 节点选择, type: select, proxies: [EmptyParent, West, East, Snell, AnyTLS, Mieru, HTTPS, DIRECT]}
  - {name: AI 服务, type: select, proxies: [节点选择, East]}
  - {name: Auto, type: url-test, proxies: [Empty, 节点选择, East]}
  - {name: Fail, type: fallback, proxies: [West, East]}
  - {name: Balance, type: load-balance, proxies: [West, East]}
  - {name: One, type: url-test, proxies: [AI 服务, West]}
  - {name: EmptyParent, type: select, proxies: [Empty, Cycle1]}
  - {name: Empty, type: select, proxies: [Snell, AnyTLS, Mieru, HTTPS]}
  - {name: Cycle1, type: select, proxies: [Cycle2]}
  - {name: Cycle2, type: select, proxies: [Cycle1]}
  - {name: Recover1, type: select, proxies: [Recover2, West]}
  - {name: Recover2, type: select, proxies: [Recover1]}
rules:
  - DOMAIN,override.test,REJECT
  - DOMAIN,ai.test,AI 服务
  - DOMAIN,blocked.test,REJECT
  - DOMAIN,auto.test,Auto
  - DOMAIN,balance.test,Balance
  - DOMAIN,one.test,One
  - DOMAIN,cycle.test,Recover1
  - DOMAIN,invalid.test,EmptyParent
  - MATCH,Fail
  - DOMAIN,after.test,East
`

func xrayGroupFixture(t *testing.T, profile string) *app {
	t.Helper()
	cfg := defaults()
	cfg.Engine = "xray"
	cfg.Feeds = []Feed{
		{ID: feedID("", "unused"), YAML: feedID("", "clash"), Name: "Other feed"},
		{ID: feedID("", "paired"), YAML: feedID("", "clash"), Base64: feedID("", "links"), Name: "Paired feed"},
	}
	a := &app{cfg: cfg, path: filepath.Join(t.TempDir(), "pxlocal.json")}
	other, paired := cfg.Feeds[0], cfg.Feeds[1]
	clash := a.cachePath(paired.ID, paired.YAML, ".yaml")
	if err := os.MkdirAll(filepath.Dir(clash), 0700); err != nil {
		t.Fatal(err)
	}
	for path, body := range map[string]string{
		clash: profile,
		a.cachePath(other.ID, other.YAML, ".yaml"):    "proxy-groups: [{name: Other, type: select, proxies: [West]}]",
		a.cachePath(paired.ID, paired.Base64, ".txt"): "socks5://127.0.0.1:10800#West\nsocks5://127.0.0.1:10801#East",
	} {
		if err := os.WriteFile(path, []byte(body), 0600); err != nil {
			t.Fatal(err)
		}
	}
	return a
}

func TestXrayPolicyGroups(t *testing.T) {
	a := xrayGroupFixture(t, testXrayGroupsYAML)
	proxies, nodes := a.xrayPolicyGroups(a.cfg)
	if len(nodes) != 2 || proxies["West"].NodeID != nodes[0].ID || proxies["East"].Type != "socks5" || proxies["Other"].Type != "" {
		t.Fatalf("unexpected node index or feed preference: %+v", proxies)
	}
	if group := proxies["节点选择"]; group.Now != "West" || !reflect.DeepEqual(group.All, []string{"West", "East", "DIRECT"}) {
		t.Fatalf("unexpected main selector: %+v", group)
	}
	for _, missing := range []string{"EmptyParent", "Empty", "Cycle1", "Cycle2", "Snell", "AnyTLS", "Mieru", "HTTPS"} {
		if _, exists := proxies[missing]; exists {
			t.Errorf("unexpected member %q", missing)
		}
	}
	if got := proxies["Auto"]; got.Now != "节点选择" || got.Type != "URLTest" {
		t.Fatalf("unexpected nested automatic group: %+v", got)
	}
	cfg := a.cfg
	cfg.XrayActive = nodes[1].ID
	cfg.XrayGroups = map[string]string{"AI 服务": "East", "节点选择": "Snell", "Auto": "East"}
	proxies, _ = a.xrayPolicyGroups(cfg)
	if proxies["节点选择"].Now != "East" || proxies["AI 服务"].Now != "East" || proxies["Auto"].Now != "节点选择" {
		t.Fatalf("unexpected group selections: %+v", proxies)
	}
	cfg.Feeds = cfg.Feeds[1:]
	cfg.Feeds[0].YAML = ""
	if groups, nodes := a.xrayPolicyGroups(cfg); len(groups) != 0 || len(nodes) != 2 {
		t.Fatalf("share-link fallback: groups=%+v nodes=%+v", groups, nodes)
	}
}

type testXrayRuntimeConfig struct {
	Outbounds []struct {
		Tag      string
		Protocol string
	}
	Routing struct {
		DomainStrategy string
		Rules          []struct {
			Domain      []string
			IP          []string
			Network     string
			OutboundTag string
			BalancerTag string
		}
		Balancers []struct {
			Tag         string
			Selector    []string
			FallbackTag string
			Strategy    struct{ Type string }
		}
	}
	Observatory struct {
		SubjectSelector []string
		ProbeURL        string
		ProbeInterval   string
	}
}

func decodeXrayRuntime(t *testing.T, body []byte, err error) testXrayRuntimeConfig {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
	var config testXrayRuntimeConfig
	if err := json.Unmarshal(body, &config); err != nil {
		t.Fatal(err)
	}
	return config
}

func TestXrayPolicyRuntime(t *testing.T) {
	a := xrayGroupFixture(t, testXrayGroupsYAML)
	a.cfg.CustomRules = []CustomRule{{Type: "domain", Value: "override.test", Action: "proxy", Enabled: true}}
	a.cfg.DelayTestURL = "https://probe.example.test/generate_204"
	active, policy, compiled, _ := a.xrayRuleConfig(a.cfg)
	routing := newXrayRouting(a.cfg, policy, compiled)
	body, err := buildXrayRuntimeJSON(a.cfg, compiled, active, "", routing)
	config := decodeXrayRuntime(t, body, err)
	west, east := xrayNodeTag(policy.nodes["West"]), xrayNodeTag(policy.nodes["East"])
	outbounds := map[string]string{}
	for _, out := range config.Outbounds {
		if outbounds[out.Tag] != "" {
			t.Fatalf("duplicate outbound %q", out.Tag)
		}
		outbounds[out.Tag] = out.Protocol
	}
	wantOuts := map[string]string{"direct": "freedom", west: "socks", east: "socks", "reject": "blackhole"}
	if !reflect.DeepEqual(outbounds, wantOuts) {
		t.Fatalf("outbounds = %+v", outbounds)
	}
	if config.Observatory.ProbeURL != a.cfg.DelayTestURL || config.Observatory.ProbeInterval != "3m" ||
		!reflect.DeepEqual(config.Observatory.SubjectSelector, []string{west, east}) {
		t.Fatalf("observatory = %+v", config.Observatory)
	}
	strategies := map[string]string{}
	for _, balancer := range config.Routing.Balancers {
		if !reflect.DeepEqual(balancer.Selector, []string{west, east}) || balancer.FallbackTag != west {
			t.Fatalf("balancer = %+v", balancer)
		}
		strategies[balancer.Tag] = balancer.Strategy.Type
	}
	if len(strategies) != 3 || strategies[routing.automatic["Auto"].tag] != "leastPing" ||
		strategies[routing.automatic["Fail"].tag] != "leastPing" || strategies[routing.automatic["Balance"].tag] != "roundRobin" {
		t.Fatalf("strategies = %+v", strategies)
	}
	routes := config.Routing.Rules
	if len(routes) != 11 || config.Routing.DomainStrategy != "AsIs" ||
		routes[0].OutboundTag != "direct" || routes[1].OutboundTag != "direct" ||
		routes[2].Domain[0] != "full:override.test" || routes[2].OutboundTag != west ||
		routes[3].OutboundTag != "reject" || routes[4].OutboundTag != west ||
		routes[6].BalancerTag != routing.automatic["Auto"].tag || routes[6].OutboundTag != "" ||
		routes[8].OutboundTag != west || routes[9].OutboundTag != west ||
		routes[10].Network != "tcp,udp" || routes[10].BalancerTag != routing.automatic["Fail"].tag {
		t.Fatalf("rule priority, targets or fallback incorrect: %s", body)
	}
	for _, tc := range []struct{ fallback, outbound string }{{"direct", "direct"}, {"proxy", west}} {
		cfg := a.cfg
		cfg.RuleFallback = tc.fallback
		if got := newXrayRouting(cfg, policy, compiled).fallback; got.tag != tc.outbound {
			t.Errorf("fallback %q = %+v", tc.fallback, got)
		}
	}
	routing.outbounds[0]["settings"].(map[string]any)["address"] = "changed"
	if active.outbound["settings"].(map[string]any)["address"] != "127.0.0.1" || active.outbound["tag"] != "proxy" {
		t.Fatal("building grouped routing modified a standalone outbound")
	}
}

func TestXrayGroupSelectPersists(t *testing.T) {
	a := xrayGroupFixture(t, testXrayGroupsYAML)
	handler := a.controlHandler("localhost", "test-token", func() {})
	request := func(method, path, body string) *httptest.ResponseRecorder {
		t.Helper()
		req := httptest.NewRequest(method, path, strings.NewReader(body))
		req.Host = "localhost"
		req.Header.Set("X-PxLocal-Token", "test-token")
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, req)
		return w
	}
	for _, invalid := range []string{
		`{"group":"Auto","name":"East"}`, `{"group":"节点选择","name":"AnyTLS"}`, `{"group":"missing","name":"West"}`,
	} {
		if w := request("POST", "/api/xray-group-select", invalid); w.Code != http.StatusBadRequest {
			t.Fatalf("accepted invalid choice: %s", invalid)
		}
	}
	old, _ := a.routing()
	for _, valid := range []string{`{"group":"节点选择","name":"East"}`, `{"group":"AI 服务","name":"节点选择"}`} {
		if w := request("POST", "/api/xray-group-select", valid); w.Code != http.StatusOK {
			t.Fatalf("group select: %d %s", w.Code, w.Body.String())
		}
	}
	saved, err := loadConfig(a.path)
	if err != nil || saved.XrayGroups["节点选择"] != "East" || saved.XrayGroups["AI 服务"] != "节点选择" ||
		saved.XrayActive != a.xrayNodes(a.cfg)[1].ID || !a.engineNeedsRestart(old, saved) || len(old.XrayGroups) != 0 {
		t.Fatalf("selection persisted incorrectly: %+v, %v", saved, err)
	}
	var state struct {
		Proxies map[string]xrayProxyView `json:"xray_proxies"`
		Main    string                   `json:"xray_main_group"`
		Assets  *xrayGeoAssets           `json:"xray_geo_assets"`
	}
	w := request("GET", "/api/state", "")
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &state) != nil || state.Main != "节点选择" ||
		state.Proxies["节点选择"].Now != "East" || state.Assets == nil || state.Assets.Geosite || state.Assets.Geoip {
		t.Fatalf("state: %s", w.Body.String())
	}
}

func TestXrayBuiltinOnlyPolicy(t *testing.T) {
	a := xrayGroupFixture(t, "proxy-groups: [{name: Policy, type: select, proxies: [DIRECT, REJECT]}]\nrules: [\"MATCH,Policy\"]")
	a.cfg.Feeds = a.cfg.Feeds[1:]
	a.cfg.Feeds[0].Base64 = ""
	a.cfg.XrayGroups = map[string]string{"Policy": "REJECT"}
	node, policy, compiled, _ := a.xrayRuleConfig(a.cfg)
	body, err := buildXrayRuntimeJSON(a.cfg, compiled, node, "", newXrayRouting(a.cfg, policy, compiled))
	config := decodeXrayRuntime(t, body, err)
	routes := config.Routing.Rules
	if node.ID != "" || len(config.Outbounds) != 2 || routes[len(routes)-1].OutboundTag != "reject" {
		t.Fatalf("unexpected built-in policy: %s", body)
	}
	if _, err := xrayRuntimeJSON(a.cfg, rules{}, node, ""); err != noXrayNodes {
		t.Fatalf("single-node mode without a node: %v", err)
	}
}
