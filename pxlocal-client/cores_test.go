package main

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
)

const testSingboxProfile = `{
  "inbounds":[{"type":"tun","tag":"tun"},{"type":"mixed","listen":"0.0.0.0","listen_port":8080}],
  "outbounds":[
    {"type":"selector","tag":"节点选择","outbounds":["示例","直连"]},
    {"type":"http","tag":"示例","server":"192.0.2.41","server_port":3128},
    {"type":"direct","tag":"直连"}],
  "route":{"auto_detect_interface":true,"final":"节点选择","rules":[{"ip_is_private":true,"outbound":"直连"}]},
  "experimental":{"clash_api":{"external_controller":"0.0.0.0:9090","secret":"ignore-me","external_ui":"/tmp/ui"}},
  "log":{"output":"/tmp/should-not-write"}
}`

const testXrayLink = "socks5://example:synthetic@192.0.2.41:1080#Test"

func TestSingboxRuntimeSafety(t *testing.T) {
	cfg := defaults()
	cfg.Mode = "global"
	body, err := singboxRuntimeJSON([]byte(testSingboxProfile), cfg, "127.0.0.1:60123", "generated-secret")
	if err != nil {
		t.Fatal(err)
	}
	for _, forbidden := range []string{"0.0.0.0", "tun", "ignore-me", "external_ui", "/tmp/", "auto_detect_interface"} {
		if strings.Contains(string(body), forbidden) {
			t.Errorf("untrusted option survived: %s", forbidden)
		}
	}
	for _, required := range []string{`"type": "http"`, `"type": "socks"`, `"listen": "127.0.0.1"`,
		`"external_controller": "127.0.0.1:60123"`, `"secret": "generated-secret"`, `"default_mode": "global"`,
		`"path": "flyxmesh-cache.db"`, `"type": "local"`, `"default_domain_resolver": "dns-local"`} {
		if !strings.Contains(string(body), required) {
			t.Errorf("missing runtime option %s", required)
		}
	}
	for _, invalid := range []string{
		strings.Replace(testSingboxProfile, `"final":`, `"rule_set":[{"type":"local","path":"private.json"}],"final":`, 1),
		strings.Replace(testSingboxProfile, `"server_port":3128`, `"server_port":3128,"tls":{"certificate_path":"private.pem"}`, 1),
	} {
		if _, err := readSingboxJSON([]byte(invalid)); err == nil {
			t.Fatal("accepted local file reference")
		}
	}
	valid := strings.Replace(testSingboxProfile, `"final":`, `"rule_set":[{"type":"remote","url":"https://example.test/set.srs"},{"type":"inline","rules":[]}],"final":`, 1)
	if _, err := readSingboxJSON([]byte(valid)); err != nil {
		t.Fatal(err)
	}
}

func TestSingboxNetworkTakeover(t *testing.T) {
	const controller = "127.0.0.1:60123"
	setTestElevation(t, false)
	cfg := defaults()
	cfg.Engine = "singbox"
	generate := func() []byte {
		t.Helper()
		body, err := singboxRuntimeJSON([]byte(testSingboxProfile), cfg, controller, "secret")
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
		Inbounds     []map[string]any `json:"inbounds"`
		Experimental struct {
			ClashAPI struct {
				Controller string `json:"external_controller"`
			} `json:"clash_api"`
		} `json:"experimental"`
		Route struct {
			AutoDetectInterface bool             `json:"auto_detect_interface"`
			Rules               []map[string]any `json:"rules"`
			Resolver            string           `json:"default_domain_resolver"`
		} `json:"route"`
	}
	if err := json.Unmarshal(body, &values); err != nil {
		t.Fatal(err)
	}
	if len(values.Inbounds) != 3 || values.Inbounds[0]["listen"] != "0.0.0.0" || values.Inbounds[1]["listen"] != "0.0.0.0" ||
		values.Experimental.ClashAPI.Controller != controller {
		t.Fatalf("unexpected listener bindings: %s", body)
	}
	wantTUN := map[string]any{
		"type": "tun", "tag": "tun-in", "address": []any{"172.19.0.1/30"},
		"auto_route": true, "strict_route": false, "stack": "mixed",
	}
	wantDNSRule := map[string]any{"protocol": "dns", "action": "hijack-dns"}
	if !reflect.DeepEqual(values.Inbounds[2], wantTUN) || !values.Route.AutoDetectInterface || values.Route.Resolver != "dns-local" ||
		len(values.Route.Rules) == 0 || !reflect.DeepEqual(values.Route.Rules[0], wantDNSRule) {
		t.Fatalf("invalid TUN or DNS settings: %s", body)
	}
	if binary := os.Getenv("SINGBOX_TEST_BIN"); binary != "" {
		checkCoreConfig(t, binary, body, "check", "-c")
	}
}

func TestXrayAllowLAN(t *testing.T) {
	const metrics = "127.0.0.1:60123"
	cfg := defaults()
	cfg.Engine, cfg.Mode = "xray", "direct"
	for _, tc := range []struct {
		allowLAN bool
		host     string
	}{{false, "127.0.0.1"}, {true, "0.0.0.0"}} {
		cfg.AllowLAN = tc.allowLAN
		body, err := xrayRuntimeJSON(cfg, rules{}, xrayNode{}, metrics)
		if err != nil {
			t.Fatal(err)
		}
		var values struct {
			Inbounds []struct{ Listen string }
			Metrics  struct{ Listen string }
		}
		if err := json.Unmarshal(body, &values); err != nil {
			t.Fatal(err)
		}
		if len(values.Inbounds) != 2 || values.Inbounds[0].Listen != tc.host || values.Inbounds[1].Listen != tc.host || values.Metrics.Listen != metrics {
			t.Fatalf("unexpected Xray listeners with allow-lan %v: %s", tc.allowLAN, body)
		}
	}
}

func TestXraySharingAndRouting(t *testing.T) {
	const uuid = "e72ffc25-fa1f-4109-831d-703be16011c0"
	vmess := `{"ps":"vmess test","add":"192.0.2.41","id":"` + uuid + `","port":443,"net":"grpc","tls":"tls","path":"example"}`
	links := []string{
		"vless://" + uuid + "@192.0.2.41:443?security=reality&type=tcp&flow=xtls-rprx-vision&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA#Reality",
		"vless://" + uuid + "@192.0.2.41:443?security=tls&type=xhttp&host=example.test&path=%2Ftest&mode=stream-one",
		"vmess://" + base64.StdEncoding.EncodeToString([]byte(vmess)),
		"trojan://password%3Ahere@192.0.2.41:443?type=ws&path=%2Ftrojan",
		"ss://" + base64.RawURLEncoding.EncodeToString([]byte("aes-128-gcm:password")) + "@192.0.2.41:443",
		"ss://" + base64.StdEncoding.EncodeToString([]byte("aes-128-gcm:password@192.0.2.41:443")),
		"https://https-node.test:443#HTTPS-only",
		"http://http-node.test:80#HTTP-only",
		testXrayLink,
		"hysteria2://pass@192.0.2.41:443",
	}
	encoded := base64.RawURLEncoding.EncodeToString([]byte(strings.Join(links, "\n")))
	nodes, err := parseXraySubscription([]byte(encoded), "test")
	if err != nil || len(nodes) != 7 {
		t.Fatalf("parsed %d nodes: %v", len(nodes), err)
	}
	for _, node := range nodes {
		if node.Protocol == "http" || node.Protocol == "https" {
			t.Fatalf("HTTP/HTTPS node leaked into Xray: %s", node.Protocol)
		}
	}
	if _, err := parseXraySubscription([]byte("http://http-node.test:80\nhttps://https-node.test:443"), "test"); !errors.Is(err, noXrayNodes) {
		t.Fatalf("HTTP/HTTPS-only feed returned %v", err)
	}
	if nodes[0].outbound["settings"].(map[string]any)["flow"] != "xtls-rprx-vision" ||
		nodes[1].outbound["streamSettings"].(map[string]any)["network"] != "xhttp" ||
		nodes[2].outbound["streamSettings"].(map[string]any)["grpcSettings"].(map[string]any)["serviceName"] != "example" ||
		nodes[3].outbound["settings"].(map[string]any)["password"] != "password:here" {
		t.Fatal("Xray transport or authentication parameters were lost")
	}
	if _, err := parseXrayURI("vless://" + uuid + "@192.0.2.41:80?type=xhttp&security=none"); !errors.Is(err, xrayRequiresSecurity) {
		t.Fatalf("expected the bundled core's public plaintext restriction: %v", err)
	}
	if _, err := parseXrayURI("vless://" + uuid + "@127.0.0.1:80?type=xhttp&security=none"); err != nil {
		t.Fatalf("private plaintext should remain supported: %v", err)
	}
	public, _ := json.Marshal(nodes)
	if strings.Contains(string(public), "password") || strings.Contains(string(public), "192.0.2.41") {
		t.Fatalf("public node list contains credentials or addresses: %s", public)
	}
	cfg := defaults()
	cfg.CustomRules = []CustomRule{
		{ID: "1", Type: "domain", Value: "direct.proxy.test", Action: "direct", Enabled: true},
		{ID: "2", Type: "ip_cidr", Value: "203.0.113.6", Action: "direct", Enabled: true},
		{ID: "3", Type: "domain_suffix", Value: "proxy.test", Action: "proxy", Enabled: true},
		{ID: "4", Type: "ip_cidr", Value: "203.0.113.0/24", Action: "proxy", Enabled: true},
	}
	compiled, err := compileRules(cfg.CustomRules, nil, "", "")
	if err != nil {
		t.Fatal(err)
	}
	for _, mode := range []string{"rule", "global", "direct"} {
		cfg.Mode = mode
		body, err := xrayRuntimeJSON(cfg, compiled, nodes[0], "")
		if err != nil {
			t.Fatal(err)
		}
		for _, required := range []string{`"listen": "127.0.0.1"`, `"protocol": "http"`,
			`"protocol": "socks"`, `"protocol": "freedom"`, "127.0.0.0/8"} {
			if !strings.Contains(string(body), required) {
				t.Errorf("%s missing %s", mode, required)
			}
		}
		if strings.Contains(string(body), `"api"`) ||
			(mode == "direct") == strings.Contains(string(body), `"tag": "proxy"`) ||
			(mode == "global") != strings.Contains(string(body), `"network": "tcp,udp"`) {
			t.Errorf("invalid %s routing", mode)
		}
		if mode == "rule" {
			direct := strings.Index(string(body), "full:direct.proxy.test")
			proxy := strings.Index(string(body), "domain:proxy.test")
			if direct < 0 || proxy <= direct || !strings.Contains(string(body), "203.0.113.0/24") {
				t.Fatal("local direct and proxy rules were lost or reordered")
			}
		}
	}
}

func TestOfficialCoreConfig(t *testing.T) {
	if os.Getenv("FLYX_TEST_SINGBOX_RULES") == "" && os.Getenv("FLYX_TEST_XRAY_PROFILE") == "" {
		t.Skip("official release fixtures are optional")
	}
	if binary := os.Getenv("SINGBOX_TEST_BIN"); binary != "" {
		if path := os.Getenv("FLYX_TEST_SINGBOX_RULES"); path != "" {
			profile, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			body, err := singboxRuntimeJSON(profile, defaults(), "127.0.0.1:0", "synthetic")
			if err != nil {
				t.Fatal(err)
			}
			checkCoreConfig(t, binary, body, "check", "-c")
		}
	}
	if binary := os.Getenv("XRAY_TEST_BIN"); binary != "" {
		if path := os.Getenv("FLYX_TEST_XRAY_PROFILE"); path != "" {
			profile, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			nodes, err := parseXraySubscription(profile, "test")
			if err != nil {
				t.Fatal(err)
			}
			for _, node := range nodes {
				t.Run(node.Protocol, func(t *testing.T) {
					body, err := xrayRuntimeJSON(defaults(), rules{}, node, "")
					if err != nil {
						t.Fatal(err)
					}
					checkCoreConfig(t, binary, body, "run", "-test", "-config")
				})
			}
		}
	}
}

func checkCoreConfig(t *testing.T, binary string, body []byte, arguments ...string) {
	t.Helper()
	dir := t.TempDir()
	path := filepath.Join(dir, "config.json")
	if err := os.WriteFile(path, body, 0600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.CommandContext(t.Context(), binary, append(arguments, path)...)
	cmd.Dir = dir
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("official config check: %v\n%s", err, output)
	}
}

func TestLocalCoreLogAndDiagnostics(t *testing.T) {
	proxies := map[string]mihomoProxy{"示例节点": {Type: "Vless"}, "token-secret": {Type: "Trojan"}}
	var logs logBuffer
	for _, reason := range []string{"timeout", "tls", "EOF", "connection refused", "407"} {
		payload := "[TCP] dial [示例节点] to target.example.test:443 [token-secret] password=do-not-export: " + reason
		summary := coreLogSummary("Mihomo", payload, proxies)
		if !strings.Contains(summary, "示例节点 (VLESS)") || !strings.Contains(strings.ToLower(summary), strings.ToLower(reason)) ||
			strings.Contains(summary, "target.example.test") || strings.Contains(summary, "token-secret") || strings.Contains(summary, "do-not-export") {
			t.Fatalf("unsafe or missing failure summary: %s", summary)
		}
		logs.add("WARN", "", summary)
	}
	if diagnostic := logs.diagnostics("running", "rule", "mihomo", nil); strings.Contains(diagnostic, "示例节点") ||
		strings.Contains(diagnostic, "target.example.test") || !strings.Contains(diagnostic, "[详细信息已隐藏]") {
		t.Fatalf("diagnostics bypassed its allowlist: %s", diagnostic)
	}
}

func TestXrayRuleFallbackRouting(t *testing.T) {
	node, err := parseXrayURI(testXrayLink)
	if err != nil {
		t.Fatal(err)
	}
	node.outbound["tag"] = "proxy"
	cfg := defaults()
	cfg.CustomRules = []CustomRule{
		{ID: "1", Type: "domain", Value: "corp.internal", Action: "direct", Enabled: true},
		{ID: "2", Type: "ip_cidr", Value: "192.0.2.0/24", Action: "direct", Enabled: true},
		{ID: "3", Type: "domain_suffix", Value: "example.com", Action: "proxy", Enabled: true},
		{ID: "4", Type: "ip_cidr", Value: "198.51.100.0/24", Action: "proxy", Enabled: true},
	}
	type route struct {
		Domain   []string `json:"domain"`
		IP       []string `json:"ip"`
		Network  string   `json:"network"`
		Outbound string   `json:"outboundTag"`
	}
	want := []route{
		{Domain: []string{"domain:localhost", "domain:local"}, Outbound: "direct"},
		{IP: []string{"0.0.0.0/8", "10.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12",
			"192.168.0.0/16", "::/128", "::1/128", "fc00::/7", "fe80::/10"}, Outbound: "direct"},
		{Domain: []string{"full:corp.internal"}, Outbound: "direct"},
		{IP: []string{"192.0.2.0/24"}, Outbound: "direct"},
		{Domain: []string{"domain:example.com"}, Outbound: "proxy"},
		{IP: []string{"198.51.100.0/24"}, Outbound: "proxy"},
	}
	for _, fallback := range []string{"", "direct", "proxy"} {
		t.Run("fallback="+fallback, func(t *testing.T) {
			cfg.RuleFallback = fallback
			compiled, err := compileRules(cfg.CustomRules, nil, fallback, "")
			if err != nil {
				t.Fatal(err)
			}
			body, err := xrayRuntimeJSON(cfg, compiled, node, "")
			if err != nil {
				t.Fatal(err)
			}
			var runtime struct {
				Inbounds []struct {
					Protocol string `json:"protocol"`
					Sniffing struct {
						Enabled   bool     `json:"enabled"`
						Dest      []string `json:"destOverride"`
						RouteOnly bool     `json:"routeOnly"`
					}
				}
				Routing struct {
					Strategy string `json:"domainStrategy"`
					Rules    []route
				}
			}
			if err := json.Unmarshal(body, &runtime); err != nil {
				t.Fatal(err)
			}
			if len(runtime.Inbounds) != 2 || runtime.Inbounds[0].Protocol != "http" || runtime.Inbounds[1].Protocol != "socks" {
				t.Fatalf("unexpected inbounds: %+v", runtime.Inbounds)
			}
			for _, inbound := range runtime.Inbounds {
				sniff := inbound.Sniffing
				if !sniff.Enabled || !sniff.RouteOnly || !slices.Equal(sniff.Dest, []string{"http", "tls", "quic"}) {
					t.Errorf("%s sniffing: %+v", inbound.Protocol, sniff)
				}
			}
			expected := want
			if fallback == "proxy" {
				expected = slices.Concat(want, []route{{Network: "tcp,udp", Outbound: "proxy"}})
			}
			sameRoute := func(l, r route) bool {
				return slices.Equal(l.Domain, r.Domain) && slices.Equal(l.IP, r.IP) && l.Network == r.Network && l.Outbound == r.Outbound
			}
			if runtime.Routing.Strategy != "AsIs" || !slices.EqualFunc(runtime.Routing.Rules, expected, sameRoute) {
				t.Fatalf("routing = %+v, want AsIs and %+v", runtime.Routing, expected)
			}
		})
	}
}

func TestParseCoreVersion(t *testing.T) {
	for _, tc := range []struct{ engine, output, want string }{
		{"mihomo", "Mihomo v1.19.34 windows amd64 with go1.25\nUse tags: example", "v1.19.34"},
		{"mihomo", "Clash Meta v1.18.3 linux amd64", "v1.18.3"},
		{"mihomo", "Mihomo Meta v1.19.35-alpha.2", "v1.19.35-alpha.2"},
		{"singbox", "sing-box version 1.14.7\r\n\r\nEnvironment: go1.25", "1.14.7"},
		{"xray", "Xray 26.11.9 (Xray, Penetrates Everything.) hash (go1.25 windows/amd64)\n", "26.11.9"},
		{"xray", "Version info: /fake/path/xray 26.11.9", ""},
		{"xray", "Xray 26.11.9/private/path", ""},
		{"singbox", "sing-box version 1.14.7-private-data", ""},
		{"https", "Mihomo v1.19.34", ""},
	} {
		if got := parseCoreVersion(tc.engine, tc.output); got != tc.want {
			t.Errorf("parseCoreVersion(%q, %q) = %q, want %q", tc.engine, tc.output, got, tc.want)
		}
	}
}

func TestCoreVersionsCache(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("executable test fixture uses POSIX shell")
	}
	dir := t.TempDir()
	cores := filepath.Join(dir, "cores")
	if err := os.Mkdir(cores, 0700); err != nil {
		t.Fatal(err)
	}
	a := &app{path: filepath.Join(dir, "pxlocal.json")}
	exe := filepath.Join(cores, "sing-box")
	count := exe + ".hits"
	writeBinary := func(version string) {
		t.Helper()
		body := "#!/bin/sh\n[ \"$1\" = version ] || exit 1\nprintf x >> \"$0.hits\"\nprintf 'sing-box version " + version + "\\n'\n"
		if err := os.WriteFile(exe, []byte(body), 0700); err != nil {
			t.Fatal(err)
		}
	}
	check := func(wantVersion, wantCount string) {
		t.Helper()
		versions := a.coreVersions(t.Context())
		if !reflect.DeepEqual(versions, map[string]string{"https": "内置", "mihomo": "", "singbox": wantVersion, "xray": ""}) {
			t.Errorf("versions: %v", versions)
		}
		hits, err := os.ReadFile(count)
		if err != nil || string(hits) != wantCount {
			t.Fatalf("probe count: %q, %v", hits, err)
		}
	}
	writeBinary("1.14.7")
	check("1.14.7", "x")
	check("1.14.7", "x")
	writeBinary("1.14.8")
	newTime := time.Now().Add(-time.Hour)
	if err := os.Chtimes(exe, newTime, newTime); err != nil {
		t.Fatal(err)
	}
	check("1.14.8", "xx")
	writeBinary("1.14.88")
	if err := os.Chtimes(exe, newTime, newTime); err != nil {
		t.Fatal(err)
	}
	check("1.14.88", "xxx")
	if err := os.Remove(exe); err != nil {
		t.Fatal(err)
	}
	check("", "xxx")
}
