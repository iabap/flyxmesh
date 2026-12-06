package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"go.yaml.in/yaml/v3"
)

func matrixFixtureTargets(base string) []siteTarget {
	var targets []siteTarget
	for _, id := range matrixSiteIDs {
		targets = append(targets, siteTarget{id: id, url: base + "/" + id})
	}
	return targets
}

func TestNodeMatrixHTTP(t *testing.T) {
	const private = "https://user:secret@hidden.invalid/credential"
	var active, peak, opened, cleanup atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/trace":
			fmt.Fprint(w, "ip=203.0.113.44\nloc=KR\n")
		case "/google":
			w.WriteHeader(204)
		case "/chatgpt":
			w.Header().Set("Cf-Mitigated", "challenge")
			w.WriteHeader(403)
		case "/netflix":
			w.WriteHeader(404)
		case "/gemini":
			w.Header().Set("Location", private)
			w.WriteHeader(302)
		default:
			w.WriteHeader(503)
			fmt.Fprint(w, private)
		}
	}))
	defer upstream.Close()

	cfg := defaults()
	cfg.Active = "current"
	for _, id := range []string{"current", "a", "b", "c", "bad"} {
		cfg.Profiles = append(cfg.Profiles, Profile{ID: id, Name: id})
	}
	a := &app{cfg: cfg, run: &proxyRuntime{}}
	env := matrixProbeEnv{
		targets: matrixFixtureTargets(upstream.URL), traceURL: upstream.URL + "/trace",
		openNode: func(ctx context.Context, _ string, p Profile, _ xrayNode) (*http.Client, func(), error) {
			if p.ID == "bad" {
				return nil, nil, errors.New(private)
			}
			n := active.Add(1)
			for previous := peak.Load(); previous < n && !peak.CompareAndSwap(previous, n); previous = peak.Load() {
			}
			opened.Add(1)
			// Keep the first two workers overlapping deterministically.
			for opened.Load() < 2 {
				select {
				case <-ctx.Done():
					return nil, nil, ctx.Err()
				case <-time.After(time.Millisecond):
				}
			}
			client := siteProbeClient(0)
			client.Transport.(*http.Transport).Proxy = nil
			return client, func() { client.CloseIdleConnections(); active.Add(-1); cleanup.Add(1) }, nil
		},
	}
	handler := a.controlHandlerWithMatrix("local.test", "token", func() {}, env)
	do := func(input string, authorized bool) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPost, "/api/node-matrix", strings.NewReader(input))
		req.Host = "local.test"
		if authorized {
			req.Header.Set("X-PxLocal-Token", "token")
		}
		res := httptest.NewRecorder()
		handler.ServeHTTP(res, req)
		return res
	}

	if res := do(`{"nodes":["a"]}`, false); res.Code != 401 {
		t.Fatalf("token protection: %d", res.Code)
	}
	if res := do(`{"nodes":["a","b","c","d","e","f","g","h","i"]}`, true); res.Code != 400 {
		t.Fatalf("node limit: %d", res.Code)
	}
	initial := a.run
	res := do(`{"nodes":["a","b","a","c","bad","https://user:secret@hidden.invalid/credential"]}`, true)
	var result nodeMatrixResponse
	if res.Code != 200 || json.Unmarshal(res.Body.Bytes(), &result) != nil {
		t.Fatalf("matrix response: %d %s", res.Code, res.Body)
	}
	if result.Engine != "https" || !slices.Equal(result.Sites, matrixSiteIDs) || len(result.Results) != 5 || peak.Load() != 2 || cleanup.Load() != 3 {
		t.Fatalf("matrix inventory/concurrency: %+v, peak=%d, cleanup=%d", result, peak.Load(), cleanup.Load())
	}
	for i, id := range []string{"a", "b", "c"} {
		row := result.Results[i]
		if row.ID != id || row.Region != "KR" || row.DelayMS <= 0 || row.Sites["google"].State != "ok" ||
			row.Sites["chatgpt"].Reason != "可达（CF 质询）" || row.Sites["netflix"].Reason != "仅自制剧（非全解锁）" ||
			row.Sites["claude"].StatusCode != 503 {
			t.Fatalf("matrix row: %+v", row)
		}
	}
	if result.Results[3].Sites["google"].State != "error" || result.Results[4].ID != "" ||
		strings.Contains(res.Body.String(), "203.0.113.44") || strings.Contains(res.Body.String(), "hidden.invalid") ||
		a.cfg.Active != "current" || a.run != initial || len(a.logs.list()) != 0 {
		t.Fatalf("privacy or isolation: %s", res.Body)
	}
}

func TestNodeMatrixIsolatedClashAndCancel(t *testing.T) {
	var selected atomic.Value
	selected.Store("")
	var stops atomic.Int32
	started := make(chan struct{}, 1)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/proxies":
			if r.Header.Get("Authorization") != "Bearer fake-control-token" {
				t.Error("missing isolated controller authentication")
			}
			sendJSON(w, map[string]any{"proxies": map[string]mihomoProxy{
				"GLOBAL": {Type: "Selector", All: []string{"one", "two", "bad", "group", "DIRECT"}},
				"one":    {Type: "SS"}, "two": {Type: "VLESS"}, "bad": {Type: "Trojan"},
				"group": {Type: "Selector", All: []string{"one"}}, "DIRECT": {Type: "Direct"},
			}})
		case "/proxies/GLOBAL":
			var input map[string]string
			_ = json.NewDecoder(r.Body).Decode(&input)
			if input["name"] == "bad" {
				http.Error(w, "private fixture", 400)
				return
			}
			selected.Store(input["name"])
			w.WriteHeader(204)
		case "/trace":
			fmt.Fprint(w, "loc=US\n")
		default:
			switch selected.Load() {
			case "one":
				w.WriteHeader(204)
			case "two":
				select {
				case started <- struct{}{}:
				default:
				}
				<-r.Context().Done()
			default:
				t.Error("probe sent before isolated selection")
				w.WriteHeader(500)
			}
		}
	}))
	defer server.Close()
	u, _ := url.Parse(server.URL)
	var port int
	_, _ = fmt.Sscan(u.Port(), &port)
	cfg := defaults()
	cfg.Engine = "mihomo"
	a := &app{cfg: cfg, run: &proxyRuntime{}}
	env := matrixProbeEnv{
		targets: matrixFixtureTargets("http://mock.invalid"), traceURL: "http://mock.invalid/trace",
		openClash: func(context.Context, Config) (*matrixClash, error) {
			controller := newMihomoController(u.Host, "fake-control-token")
			return &matrixClash{controller, port, "GLOBAL", "Proxy", func() {
				controller.client.CloseIdleConnections()
				stops.Add(1)
			}}, nil
		},
	}
	result, err := a.probeNodeMatrix(t.Context(), []string{"bad", "group", "DIRECT", "one"}, env)
	if err != nil || result.Group != "Proxy" || result.Results[0].Error != "隔离内核无法切换到此节点" ||
		result.Results[1].ID != "" || result.Results[2].ID != "" || result.Results[3].Region != "US" || stops.Load() != 1 {
		t.Fatalf("Clash result: %+v %v", result, err)
	}

	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() {
		_, err := a.probeNodeMatrix(ctx, []string{"two"}, env)
		done <- err
	}()
	select {
	case <-started:
		cancel()
	case <-ctx.Done():
		t.Fatal("isolated matrix request did not start")
	}
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) || stops.Load() != 2 {
			t.Fatalf("cancel: %v, stops=%d", err, stops.Load())
		}
	case <-time.After(time.Second):
		t.Fatal("matrix probes did not return promptly on cancellation")
	}
}

func TestNodeMatrixCoreConfig(t *testing.T) {
	cfg := defaults()
	cfg.Engine = "mihomo"
	isolated := defaults()
	isolated.Engine, isolated.Mode = "mihomo", "global"
	body := []byte(`allow-lan: true
external-controller: 0.0.0.0:9999
tun: {enable: true}
profile: {store-selected: true}
proxies: [{name: alpha, type: socks5, server: node.invalid, port: 1080}]
proxy-groups: [{name: Proxy, type: select, proxies: [alpha]}]
rules: ["MATCH,Proxy"]
`)
	data, group, main, err := matrixClashConfig(body, cfg, isolated, "127.0.0.1:10000", "stub")
	var parsed map[string]any
	if err != nil || yaml.Unmarshal(data, &parsed) != nil || group != "GLOBAL" || main != "Proxy" ||
		parsed["allow-lan"] != false || parsed["mode"] != "global" || parsed["external-controller"] != "127.0.0.1:10000" ||
		parsed["profile"].(map[string]any)["store-selected"] != false || parsed["tun"].(map[string]any)["enable"] != false {
		t.Fatalf("Mihomo isolation: %s %s %v", group, main, err)
	}

	cfg.Engine, isolated.Engine = "singbox", "singbox"
	data, group, main, err = matrixClashConfig([]byte(`{
	  "experimental":{"cache_file":{"enabled":true,"path":"shared.db"}},
	  "inbounds":[{"type":"tun","auto_route":true}],
	  "route":{"final":"main","auto_detect_interface":true},
	  "outbounds":[{"type":"selector","tag":"main","outbounds":["alpha","direct"]},
	               {"type":"direct","tag":"direct"},
	               {"type":"socks","tag":"alpha","server":"node.invalid","server_port":1080}]
	}`), cfg, isolated, "127.0.0.1:10001", "stub")
	encoded := string(data)
	if err != nil || group != "flyxmesh-matrix" || main != "main" || strings.Contains(encoded, "shared.db") ||
		strings.Contains(encoded, "auto_route") || !strings.Contains(encoded, `"cache_file":{"enabled":false}`) ||
		!strings.Contains(encoded, `"outbounds":["alpha"],"tag":"flyxmesh-matrix"`) ||
		!strings.Contains(encoded, `"final":"flyxmesh-matrix"`) {
		t.Fatalf("sing-box isolation: %s %s %v", group, main, err)
	}
}

func TestMatrixRegionRejectsInvalidLocations(t *testing.T) {
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(w, "ip=203.0.113.44\nloc=US-extra\nloc=12\nloc=br\n")
	}))
	defer s.Close()
	if region := probeMatrixRegion(t.Context(), s.Client(), s.URL); region != "" {
		t.Fatalf("accepted invalid region %q", region)
	}
}
