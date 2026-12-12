package handler

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"go-backend/internal/auth"
	"go-backend/internal/kernel"
	"go-backend/internal/store/model"
)

func TestRoutingLibraryAndSharedProfile(t *testing.T) {
	router, h, repository, secret := setupUsersTestRouter(t)
	token, err := auth.GenerateToken(1, "admin_user", 0, secret)
	if err != nil {
		t.Fatal(err)
	}
	const prefix = "/api/v1/subscription/"
	call := func(path string, req any, success bool) map[string]any {
		t.Helper()
		got := postJSON(t, router, token, prefix+path, req)
		if (got.Code == 0) != success {
			t.Fatalf("%s expected success %t, got %v", path, success, got)
		}
		b, _ := json.Marshal(got)
		if strings.Contains(string(b), "source-secret") {
			t.Fatalf("leak in %s", path)
		}
		data, _ := got.Data.(map[string]any)
		return data
	}
	var payload atomic.Value
	payload.Store("payload:\n  - +.blocked.example\n")
	remote := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("token") != "source-secret" {
			http.Error(w, "refused", 403)
			return
		}
		_, _ = w.Write([]byte(payload.Load().(string)))
	}))
	defer remote.Close()
	save := map[string]any{"name": "GFW", "url": remote.URL + "/private?token=source-secret", "format": "clash", "intervalHours": 1}
	call("routing/library/save", save, false)
	if err := repository.UpsertConfig(fetchAllowLocalConfigKey, "true", time.Now().UnixMilli()); err != nil {
		t.Fatal(err)
	}
	id := int64(call("routing/library/save", save, true)["id"].(float64))
	libReq := map[string]any{"id": id}
	p := kernel.SubscriptionRouting{Mode: "gfw", GFWLibraryID: id}
	profile := map[string]any{"name": "Devices", "routing": p}
	pid := int64(call("routing/profile/save", profile, true)["id"].(float64))
	profile["id"] = pid
	call("routing/library/delete", libReq, false)
	info := call("routing/list", nil, true)
	if row := info["libraries"].([]any)[0].(map[string]any); row["used"] != float64(1) || row["count"] != float64(1) || row["content"] != nil || row["url"] != nil {
		t.Fatal("library list omitted usage or leaked snapshot")
	}
	preview := func(host, target string) {
		t.Helper()
		res := call("routing/preview", map[string]any{"profileId": pid, "destination": host}, true)
		if res["target"] != target {
			t.Fatalf("%s preview %+v", host, res)
		}
	}
	preview("a.blocked.example", "节点选择")
	node := seedRelayTargetNode(t, repository, "profile", "203.0.113.1")
	xray := seedChainKernel(t, repository, node, kernel.TypeXray)
	seedChainInbound(t, repository, xray, "香港 01", kernel.Inbound{Protocol: kernel.ProtocolShadowsocks, Port: 8388, Settings: kernel.Settings{Method: "aes-128-gcm", Password: "owner"}}, 0)
	group := model.NodeGroup{Name: "profile", SourceAll: 1}
	if err := repository.SaveNodeGroup(&group); err != nil {
		t.Fatal(err)
	}
	req := subscriptionRequest{Name: "laptop", GroupIDs: []int64{group.ID}, Options: subPipeline{Rules: true, RoutingProfileID: pid}}
	tokens := []string{}
	for _, name := range []string{"laptop", "phone"} {
		req.Name = name
		tokens = append(tokens, call("save", req, true)["token"].(string))
	}
	verify := func(want string) {
		t.Helper()
		for _, key := range tokens {
			rec := httptest.NewRecorder()
			h.openSubscription(rec, httptest.NewRequest("GET", "/api/v1/open_api/sub/"+key+"?format=clash", nil))
			body := rec.Body.String()
			if rec.Code != 200 || !strings.Contains(body, want) || strings.Contains(body, "source-secret") || strings.Contains(body, "private?") {
				t.Fatalf("feed missing %q or leaked source, code %d", want, rec.Code)
			}
		}
	}
	verify("DOMAIN-SUFFIX,blocked.example,节点选择")
	call("routing/profile/delete", map[string]int64{"id": pid}, false)
	p.Direct = "safe.blocked.example"
	profile["routing"] = p
	call("routing/profile/save", profile, true)
	preview("safe.blocked.example", "DIRECT")
	verify("DOMAIN-SUFFIX,safe.blocked.example,DIRECT")
	payload.Store("payload: ['DOMAIN,bad.example,proxy']")
	call("routing/library/refresh", libReq, false)
	row, err := repository.RuleLibrary(id)
	if err != nil || row.LastError == "" || !strings.Contains(row.Content, "blocked.example") {
		t.Fatal("failed refresh lost previous snapshot or error")
	}
	verify("DOMAIN-SUFFIX,blocked.example,节点选择")
	payload.Store("payload: ['+.new.example']")
	h.refreshDueRuleLibraries(t.Context(), time.Now().Add(2*time.Hour))
	preview("a.blocked.example", "DIRECT")
	preview("a.new.example", "节点选择")
	verify("DOMAIN-SUFFIX,new.example,节点选择")
	req.Options.RoutingProfileID = pid + 1024
	call("save", req, false)
	call("preview", req, false)
	if got := postJSON(t, router, "", prefix+"routing/list", nil); got.Code == 0 {
		t.Fatal("unauthenticated routing list")
	}
	p.Mode = "smart"
	p.GFWLibraryID = 0
	profile["routing"] = p
	call("routing/profile/save", profile, true)
	call("routing/library/delete", libReq, true)
	verify("DOMAIN-SUFFIX,douyin.com,DIRECT")
}
