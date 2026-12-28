package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestTrayTUNState(t *testing.T) {
	for _, tc := range []struct {
		engine                        string
		elevated, switching, disabled bool
		label                         string
	}{
		{"mihomo", false, false, true, "TUN 透明代理（需管理员权限）"},
		{"https", true, false, true, "TUN 透明代理（仅 Mihomo/sing-box）"},
		{"xray", true, false, true, "TUN 透明代理（仅 Mihomo/sing-box）"},
		{"singbox", true, true, true, "TUN 透明代理"},
		{"mihomo", true, false, false, "TUN 透明代理"},
	} {
		if label, disabled := trayTUNState(tc.engine, tc.elevated, tc.switching); label != tc.label || disabled != tc.disabled {
			t.Errorf("engine %s, elevated=%t: %q, disabled=%t", tc.engine, tc.elevated, label, disabled)
		}
	}
}

func TestTrayDuplicateNamesFollowSourceOrder(t *testing.T) {
	cfg := defaults()
	cfg.Profiles = []Profile{
		{ID: "other", Name: "东京", Feed: "another-feed"},
		{ID: "a", Name: "东京"}, {ID: "b", Name: "大阪"},
	}
	for i := range trayNodeLimit {
		id := fmt.Sprint(i)
		cfg.Profiles = append(cfg.Profiles, Profile{ID: id, Name: "测试 " + id})
	}
	cfg.Profiles = append(cfg.Profiles, Profile{ID: "c", Name: "东京"})
	cfg.Active = "c"
	cfg.migrateSources("")
	cfg.SourceStates[""] = sourceState{Favorites: map[string][]string{"https": {"c"}}}
	menu := (&app{}).trayNodes(t.Context(), cfg, nil)
	if menu.title != "节点选择 · 东京 #2" || len(menu.items) != trayNodeLimit ||
		menu.items[0].label != "★ 东京 #2" || !menu.items[0].checked || menu.items[0].input.ID != "c" ||
		menu.items[1].label != "东京 #1" || menu.items[1].input.ID != "a" || menu.items[2].label != "大阪" {
		t.Fatalf("ambiguous selection in tray: %+v", menu)
	}
}

func TestTrayNodesHTTPSAndXray(t *testing.T) {
	a := &app{path: filepath.Join(t.TempDir(), "pxlocal.json")}
	cfg := defaults()
	for i := range 20 {
		id := fmt.Sprint(i)
		cfg.Profiles = append(cfg.Profiles, Profile{ID: id, Name: "节点 " + id})
	}
	cfg.Active = "4"
	menu := a.trayNodes(t.Context(), cfg, nil)
	if menu.action != "select" || menu.title != "节点选择 · 节点 4" ||
		len(menu.items) != 16 || !menu.items[4].checked || menu.items[4].input.ID != "4" || menu.items[5].checked {
		t.Fatalf("unexpected HTTPS menu: %+v", menu)
	}
	cfg.migrateSources("")
	cfg.SourceStates[""] = sourceState{Favorites: map[string][]string{"https": {"18"}}}
	menu = a.trayNodes(t.Context(), cfg, nil)
	if len(menu.items) != trayNodeLimit || menu.items[0].input.ID != "18" || !menu.items[5].checked ||
		menu.items[0].label != "★ 节点 18" || menu.items[1].input.ID != "0" {
		t.Fatalf("favorite should be reachable even beyond tray limit: %+v", menu)
	}
	cfg.Engine = "xray"
	feed := Feed{ID: uniqueID(), Base64: uniqueID()}
	cfg.Feeds = []Feed{feed}
	cfg.ActiveFeedID = feed.ID
	path := a.cachePath(feed.ID, feed.Base64, ".txt")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	var links strings.Builder
	for i := range 19 {
		fmt.Fprintf(&links, "socks5://192.0.2.44:%d#Test%d\n", 1080+i, i)
	}
	if err := os.WriteFile(path, []byte(links.String()), 0600); err != nil {
		t.Fatal(err)
	}
	nodes := a.xrayNodes(cfg)
	if len(nodes) != 19 {
		t.Fatalf("fixture yielded %d Xray nodes", len(nodes))
	}
	cfg.XrayActive = nodes[2].ID
	menu = a.trayNodes(t.Context(), cfg, nil)
	if menu.action != "xray-select" || menu.title != "节点选择 · Test2" || len(menu.items) != 16 ||
		!menu.items[2].checked || menu.items[2].input.ID != cfg.XrayActive || menu.items[0].checked {
		t.Fatalf("unexpected Xray menu: %+v", menu)
	}
}

func TestTrayMainGroup(t *testing.T) {
	proxies := make(map[string]mihomoProxy)
	for _, name := range []string{"GLOBAL", "节点选择", "Proxy", "Beta", "Alpha"} {
		proxies[name] = mihomoProxy{Type: "Selector", All: []string{"Test"}}
	}
	for _, tc := range []struct{ mode, want, remove string }{
		{"global", "GLOBAL", "GLOBAL"}, {"rule", "节点选择", "节点选择"}, {"rule", "Proxy", "Proxy"}, {"rule", "Alpha", ""},
	} {
		if name, _ := trayMainGroup(tc.mode, proxies); name != tc.want {
			t.Errorf("mode %s: got %q, want %q", tc.mode, name, tc.want)
		}
		delete(proxies, tc.remove)
	}
}

func TestTrayNodesUsesXrayMainSelector(t *testing.T) {
	a := xrayGroupFixture(t, testXrayGroupsYAML)
	a.cfg.XrayGroups = map[string]string{"节点选择": "DIRECT"}
	menu := a.trayNodes(t.Context(), a.cfg, nil)
	if menu.action != "xray-group-select" || menu.title != "节点选择 · DIRECT" || len(menu.items) != 3 {
		t.Fatalf("unexpected Xray selector menu: %+v", menu)
	}
	east, direct := menu.items[1], menu.items[2]
	if east.checked || east.input.Group != "节点选择" || east.input.Name != "East" ||
		east.input.expectedEngine != "xray" || !direct.checked {
		t.Fatalf("unexpected selector actions: %+v", menu.items)
	}
}

func TestTrayClashSnapshot(t *testing.T) {
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/proxies" {
			t.Error("unexpected controller path")
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"proxies": map[string]mihomoProxy{
			"Proxy": {Type: "Selector", Now: "Test2", All: []string{"Test1", "Test2"}},
		}})
	})
	srv := httptest.NewServer(handler)
	defer srv.Close()
	runtime := &mihomoRuntime{controller: newMihomoController(strings.TrimPrefix(srv.URL, "http://"), "test")}
	a := &app{}
	cfg := defaults()
	cfg.Engine = "singbox"
	menu := a.trayNodes(t.Context(), cfg, runtime)
	if menu.action != "mihomo-select" || menu.title != "节点选择 · Test2" || len(menu.items) != 2 ||
		!menu.items[1].checked || menu.items[1].input.Group != "Proxy" || menu.items[1].input.expectedRuntime != runtime {
		t.Fatalf("unexpected selector menu: %+v", menu)
	}
	slow := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { <-r.Context().Done() }))
	defer slow.Close()
	unavailable := &mihomoRuntime{controller: newMihomoController(strings.TrimPrefix(slow.URL, "http://"), "test")}
	ctx, cancel := context.WithTimeout(t.Context(), 2*trayNodeTimeout)
	defer cancel()
	for _, run := range []proxyEngine{nil, unavailable} {
		menu = a.trayNodes(ctx, cfg, run)
		if len(menu.items) != 1 || !menu.items[0].disabled || menu.items[0].label != "请打开主窗口切换节点" {
			t.Fatalf("unexpected fallback menu: %+v", menu)
		}
	}
	if ctx.Err() != nil {
		t.Fatal("controller lookup exceeded its short timeout")
	}
}
