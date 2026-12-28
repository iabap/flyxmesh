package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestProbeRequiresTargetSpecificMihomoVerdict(t *testing.T) {
	const other = "https://example.org/204?token=private"
	for _, verdict := range []string{"true", "false", "missing"} {
		t.Run(verdict, func(t *testing.T) {
			mock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				var probe string
				if verdict != "missing" {
					probe = fmt.Sprintf(`,%q:{"alive":%s,"history":[{"delay":12}]}`, defaultDelayURL, verdict)
				}
				record := fmt.Sprintf(`{"type":"HTTP","history":[{"delay":99}],"extra":{%q:{"alive":true,"history":[{"delay":99}]}%s}}`, other, probe)
				switch r.URL.Path {
				case "/proxies":
					fmt.Fprintf(w, `{"proxies":{"Test":%s}}`, record)
				case "/proxies/Test/delay":
					if r.URL.Query().Get("expected") != "204" {
						t.Errorf("missing expected status")
					}
					fmt.Fprint(w, `{"delay":12}`)
				case "/proxies/Test":
					fmt.Fprint(w, record)
				default:
					t.Errorf("unexpected path %q", r.URL.Path)
				}
			}))
			defer mock.Close()
			controller := newMihomoController(mock.Listener.Addr().String(), "fixture")
			_, err := controller.delay(t.Context(), "Test", false, "")
			if (err == nil) != (verdict == "true") {
				t.Fatalf("unexpected verdict %v", err)
			}
			nodes, err := controller.displayProxies(t.Context(), "")
			if err != nil {
				t.Fatal(err)
			}
			node := nodes["Test"]
			if node.Type != "HTTP" || (len(node.History) != 0) != (verdict == "true") {
				t.Fatalf("unexpected history %+v", node)
			}
			body, _ := json.Marshal(nodes)
			if strings.Contains(string(body), "private") || strings.Contains(string(body), "99") {
				t.Fatalf("another target escaped into UI: %s", body)
			}
		})
	}
}

func TestXrayProbeLookupTracksOnlyActiveFeedVersion(t *testing.T) {
	a := xrayGroupFixture(t, testXrayGroupsYAML)
	a.cfg.ActiveFeedID = a.cfg.Feeds[1].ID
	nodes := a.xrayNodes(a.cfg)
	if len(nodes) != 2 {
		t.Fatal(nodes)
	}
	cache := a.beginXrayProbe()
	if cache == nil {
		t.Fatal("missing probe lookup")
	}
	var group sync.WaitGroup
	for i := 0; i < 12; i++ {
		group.Go(func() {
			node, ok := a.xrayProbeNode(a.beginXrayProbe(), nodes[i%2].ID)
			if !ok || node.Name != nodes[i%2].Name {
				t.Error("wrong lookup")
			}
		})
	}
	group.Wait()
	if _, ok := a.xrayProbeNode(cache, "missing"); ok {
		t.Fatal("silently selected first node")
	}
	edit := func(next Config) {
		a.refreshProbeLookupLocked(next)
		a.cfg = next
		if _, ok := a.xrayProbeNode(cache, nodes[0].ID); ok {
			t.Fatal("stale index")
		}
		cache = a.beginXrayProbe()
	}
	next := a.cfg
	next.Feeds = append([]Feed{}, next.Feeds...)
	next.Feeds[1].ExcludeKeywords = []string{nodes[0].Name}
	edit(next)
	if _, ok := a.xrayProbeNode(cache, nodes[0].ID); ok {
		t.Fatal("excluded node remains available")
	}
	next.DelayTestURL = "https://example.com/204"
	edit(next)
	next.Engine = "https"
	edit(next)
	if cache != nil {
		t.Fatal("wrong engine")
	}
	if result := measuredProbe(time.Nanosecond, nil); result.LatencyMS != 1 {
		t.Fatal(result)
	}
}
