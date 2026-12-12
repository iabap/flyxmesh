package main

import (
	"encoding/json"
	"path/filepath"
	"strings"
	"testing"
)

func TestFeedDNSOptIn(t *testing.T) {
	c := defaults()
	c.Engine = "mihomo"
	c.ActiveFeedID = "feed"
	c.Feeds = []Feed{{ID: "feed", YAML: "yaml", Singbox: "json"}, {ID: "other", YAML: "yaml", Singbox: "json"}}
	const mh = "proxies: []\nrules: [\"MATCH,DIRECT\"]\ndns:\n  enable: true\n  listen: 0.0.0.0:5353\n  nameserver: [tls://dns.google:853]\n  nameserver-policy: {\"+.jd.com\": system}\n  unknown: not-copied\n"
	const sg = `{"outbounds":[{"type":"direct","tag":"direct"}],"dns":{"servers":[{"type":"tls","tag":"resolver","server":"8.8.8.8"}],"final":"resolver"},"route":{"final":"direct"}}`
	for _, on := range []bool{false, true} {
		c.Feeds[0].UseSubscriptionDNS = on
		c.Engine = "mihomo"
		body, err := mihomoRuntimeYAML([]byte(mh), c, "127.0.0.1:9090", "local")
		if err != nil {
			t.Fatal(err)
		}
		if strings.Contains(string(body), "dns.google") != on || strings.Contains(string(body), "jd.com") != on || strings.Contains(string(body), "5353") || strings.Contains(string(body), "not-copied") {
			t.Fatalf("incorrect Mihomo settings, opt-in %t: %s", on, body)
		}
		c.Engine = "singbox"
		body, err = singboxRuntimeJSON([]byte(sg), c, "127.0.0.1:9090", "local")
		if err != nil {
			t.Fatal(err)
		}
		if strings.Contains(string(body), "8.8.8.8") != on || strings.Contains(string(body), "flyxmesh-bootstrap") != on {
			t.Fatalf("incorrect sing-box settings, opt-in %t: %s", on, body)
		}
		var parsed map[string]any
		if err := json.Unmarshal(body, &parsed); err != nil {
			t.Fatal(err)
		}
	}
	c.ActiveFeedID = "other"
	body, err := singboxRuntimeJSON([]byte(sg), c, "", "")
	if err != nil || strings.Contains(string(body), "8.8.8.8") {
		t.Fatalf("DNS leaked to a different feed: %v", err)
	}
	if _, err := singboxRuntimeJSON([]byte(strings.Replace(sg, `"type":"tls"`, `"type":"hosts","path":"/unsafe"`, 1)), c, "", ""); err == nil {
		t.Error("accepted an external hosts file")
	}
}

func TestFeedDNSPreservedOnSync(t *testing.T) {
	a := &app{cfg: defaults(), path: filepath.Join(t.TempDir(), "config.json")}
	feed := Feed{ID: uniqueID(), Name: "Routing", Kind: "mihomo", URL: "https://feed.example.com/sub"}
	bodies := feedBodies{yaml: []byte("proxies: []\nrules: [\"MATCH,DIRECT\"]\n")}
	if err := a.saveFeed(feed, bodies, nil, false, false); err != nil {
		t.Fatal(err)
	}
	a.cfg.Engine = "mihomo"
	a.cfg.ActiveFeedID = feed.ID
	before, _ := a.routing()
	if err := a.action("feed-dns", actionInput{Enabled: true, ID: "stale"}); err == nil {
		t.Fatal("accepted stale source")
	}
	if err := a.action("feed-dns", actionInput{Enabled: true, ID: feed.ID}); err != nil {
		t.Fatal(err)
	}
	after, _ := a.routing()
	if !a.engineNeedsRestart(before, after) {
		t.Fatal("running core would keep old DNS")
	}
	if err := a.saveFeed(feed, bodies, nil, false, true); err != nil {
		t.Fatal(err)
	}
	saved, _ := a.routing()
	if !saved.clashFeed("mihomo").UseSubscriptionDNS {
		t.Fatal("lost per-feed DNS setting on refresh")
	}
	b := a.exportBackup(true)
	if len(b.Data.Feeds) != 1 || !b.Data.Feeds[0].UseSubscriptionDNS {
		t.Fatal("backup omitted per-feed setting")
	}
	local := backupFeed{ID: uniqueID(), Name: "Offline", Kind: "mihomo", UseSubscriptionDNS: true}
	if err := local.normalize(); err != nil {
		t.Fatalf("offline DNS preference rejected on restore: %v", err)
	}
}
