package contract_test

import (
	"bytes"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"

	"go-backend/internal/http/handler"
	"go-backend/internal/http/response"
	"go-backend/internal/kernel"
	"go-backend/internal/store/model"
	"go-backend/internal/store/repo"
)

func callHandlerMuxPOST(t *testing.T, mux http.Handler, path string, payload interface{}) response.R {
	t.Helper()
	var body []byte
	if payload != nil {
		var err error
		body, err = json.Marshal(payload)
		if err != nil {
			t.Fatal(err)
		}
	} else {
		body = []byte("{}")
	}
	req := httptest.NewRequest(http.MethodPost, path, bytes.NewReader(body))
	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, req)
	var reply response.R
	if err := json.Unmarshal(rec.Body.Bytes(), &reply); err != nil {
		t.Fatalf("decode %s response: %v (raw=%s)", path, err, rec.Body.String())
	}
	return reply
}

func TestStaticProxyListIncludesOlderEntriesBeyondFirstPage(t *testing.T) {
	r, err := repo.Open(t.TempDir() + "/sp-pool.db")
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	mux := http.NewServeMux()
	handler.New(r, "contract-test-jwt-secret").Register(mux)
	now := time.Now().UnixMilli()
	rows := make([]*model.StaticProxy, 501)
	for i := range rows {
		rows[i] = &model.StaticProxy{
			Name: fmt.Sprintf("proxy-%03d", i), Protocol: "socks5", Host: "192.0.2.1",
			Port: 1080, Enabled: true, Revision: 1, CreatedAt: now, UpdatedAt: now,
		}
	}
	if err := r.CreateStaticProxiesTx(rows); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		body  map[string]int
		count int
		last  string
	}{
		{map[string]int{}, 501, "proxy-000"},
		{map[string]int{"page": 1, "pageSize": 500}, 500, "proxy-001"},
		{map[string]int{"page": 2, "pageSize": 500}, 1, "proxy-000"},
	} {
		res := callHandlerMuxPOST(t, mux, "/api/v1/static-proxy/list", tc.body)
		if res.Code != 0 {
			t.Fatal(res.Msg)
		}
		data := res.Data.(map[string]interface{})
		items := data["items"].([]interface{})
		if data["total"] != float64(len(rows)) || len(items) != tc.count ||
			items[len(items)-1].(map[string]interface{})["name"] != tc.last {
			t.Fatalf("filter %v: total=%v count=%d, expected %d ending in %s", tc.body, data["total"], len(items), tc.count, tc.last)
		}
	}
}

func TestStaticProxyEndToEndRebindSubscriptionAndRedaction(t *testing.T) {
	r, err := repo.Open(t.TempDir() + "/sp-contract.db")
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	h := handler.New(r, "contract-test-jwt-secret")
	mux := http.NewServeMux()
	h.Register(mux)

	now := time.Now().UnixMilli()
	entryNode := &model.Node{Name: "HK-Entry", Secret: "sec-entry", ServerIP: "198.51.100.1", Port: "20000-30000", TCPListenAddr: "[::]", UDPListenAddr: "[::]", Status: 1, CreatedTime: now, UpdatedTime: sql.NullInt64{Int64: now, Valid: true}}
	landingNode := &model.Node{Name: "JP-Landing", Secret: "sec-landing", ServerIP: "198.51.100.2", Port: "10000-20000", TCPListenAddr: "[::]", UDPListenAddr: "[::]", Status: 1, CreatedTime: now, UpdatedTime: sql.NullInt64{Int64: now, Valid: true}}
	if err := r.DB().Create(entryNode).Error; err != nil {
		t.Fatal(err)
	}
	if err := r.DB().Create(landingNode).Error; err != nil {
		t.Fatal(err)
	}
	xrayKernel := &model.NodeKernel{
		NodeID:      landingNode.ID,
		KernelType:  kernel.TypeXray,
		Version:     "25.10.15",
		Status:      "running",
		Enabled:     1,
		CreatedTime: now,
		UpdatedTime: now,
	}
	if err := r.CreateNodeKernel(xrayKernel); err != nil {
		t.Fatal(err)
	}
	settingsJSON, _ := json.Marshal(kernel.Settings{UUID: "00000000-0000-4000-8000-000000000001"})
	transportJSON, _ := json.Marshal(kernel.Transport{Type: kernel.TransportTCP})
	securityJSON, _ := json.Marshal(kernel.Security{Type: kernel.SecurityTLS, SNI: "jp.example.com"})
	inbound := &model.NodeInbound{
		KernelID:    xrayKernel.ID,
		NodeID:      landingNode.ID,
		Name:        "JP-VLESS",
		Protocol:    kernel.ProtocolVLESS,
		Listen:      "::",
		Port:        1443,
		Settings:    string(settingsJSON),
		Transport:   string(transportJSON),
		Security:    string(securityJSON),
		Enabled:     1,
		CreatedTime: now,
		UpdatedTime: now,
	}
	if err := r.CreateNodeInbound(inbound); err != nil {
		t.Fatal(err)
	}

	// Create tunnel + forward + NodeInboundRelay.
	tunnel := &model.Tunnel{Name: "HK-JP-Tunnel", Type: 2, Status: 1, CreatedTime: now, UpdatedTime: now}
	if err := r.DB().Create(tunnel).Error; err != nil {
		t.Fatal(err)
	}
	fwd := &model.Forward{
		UserID:      1,
		UserName:    "admin",
		Name:        "HK-JP-Relay-Fwd",
		TunnelID:    tunnel.ID,
		RemoteAddr:  "198.51.100.2:1443",
		Status:      1,
		CreatedTime: now,
		UpdatedTime: now,
	}
	if err := r.DB().Create(fwd).Error; err != nil {
		t.Fatal(err)
	}
	fp := &model.ForwardPort{ForwardID: fwd.ID, NodeID: entryNode.ID, Port: 25001}
	if err := r.DB().Create(fp).Error; err != nil {
		t.Fatal(err)
	}
	relay := &model.NodeInboundRelay{
		InboundID:   inbound.ID,
		ForwardID:   fwd.ID,
		Name:        "HK专线",
		Managed:     1,
		CreatedTime: now,
	}
	if err := r.CreateInboundRelay(relay); err != nil {
		t.Fatal(err)
	}

	// Import 2 static proxies via import endpoint.
	importReply := callHandlerMuxPOST(t, mux, "/api/v1/static-proxy/import", map[string]interface{}{
		"text":            "203.0.113.10:1080:upUserA:upPassSecretA\nhttp://upUserB:upPassSecretB@203.0.113.20:8080#Static-US-B",
		"defaultProtocol": "socks5",
		"remarkSeparator": "|",
	})
	if importReply.Code != 0 {
		t.Fatalf("import failed: %+v", importReply)
	}
	importData := importReply.Data.(map[string]interface{})
	createdIDsRaw := importData["createdIds"].([]interface{})
	proxyAID := int64(createdIDsRaw[0].(float64))
	proxyBID := int64(createdIDsRaw[1].(float64))

	// Create NodeGroup & Share Subscription (eligible: TrafficLimit=0, MaxOnlineIPs=0).
	group := &model.NodeGroup{Name: "StaticGroup", SourceAll: 0, CreatedTime: now, UpdatedTime: now}
	if err := r.SaveNodeGroup(group); err != nil {
		t.Fatal(err)
	}
	sub := &model.Subscription{
		Name:        "CustomerSub",
		Kind:        model.SubscriptionShare,
		Token:       strings.Repeat("c", 32),
		UUID:        "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
		Password:    "sub-pass-1",
		GroupIDs:    strconv.FormatInt(group.ID, 10),
		Enabled:     1,
		CreatedTime: now,
		UpdatedTime: now,
	}
	if err := r.SaveSubscription(sub); err != nil {
		t.Fatal(err)
	}

	// Batch create bindings (direct + tunnel) x proxyA.
	batchReply := callHandlerMuxPOST(t, mux, "/api/v1/static-proxy-binding/batch-create", map[string]interface{}{
		"sources": []map[string]interface{}{
			{"sourceType": "node", "sourceId": inbound.ID},
			{"sourceType": "tunnel", "sourceId": tunnel.ID, "sourceRelayId": relay.ID},
		},
		"staticProxyIds": []int64{proxyAID},
		"groupIds":       []int64{group.ID},
	})
	if batchReply.Code != 0 {
		t.Fatalf("batch-create failed: %+v", batchReply)
	}
	bData := batchReply.Data.(map[string]interface{})
	if int(bData["createdCount"].(float64)) != 2 {
		t.Fatalf("expected 2 created bindings, got %+v", bData)
	}
	tunnelBindingID := int64(bData["createdIds"].([]interface{})[1].(float64))

	// Issue standalone export token on tunnelBindingID.
	tokReply := callHandlerMuxPOST(t, mux, "/api/v1/static-proxy-binding/export-token", map[string]interface{}{
		"id": tunnelBindingID,
	})
	if tokReply.Code != 0 {
		t.Fatalf("export-token failed: %+v", tokReply)
	}
	tokenPath := tokReply.Data.(map[string]interface{})["path"].(string)

	// Fetch standalone Base64, Clash, sing-box, Surge subscriptions before rebind.
	fetchSub := func(url string) string {
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, url, nil))
		if rec.Code != http.StatusOK {
			t.Fatalf("GET %s returned %d: %s", url, rec.Code, rec.Body.String())
		}
		for _, forbidden := range []string{"203.0.113.10", "1080", "upUserA", "upPassSecretA"} {
			if strings.Contains(rec.Header().Get("Content-Disposition"), forbidden) {
				t.Fatalf("subscription header leaked %q: %s", forbidden, rec.Header().Get("Content-Disposition"))
			}
		}
		return rec.Body.String()
	}
	base64Before := fetchSub(tokenPath + "?format=base64")
	decodedBefore, _ := base64.StdEncoding.DecodeString(base64Before)
	clashBefore := fetchSub(tokenPath + "?format=clash")
	singboxBefore := fetchSub(tokenPath + "?format=singbox")
	surgeBefore := fetchSub(tokenPath + "?format=surge")

	for _, body := range []string{string(decodedBefore), clashBefore, singboxBefore, surgeBefore} {
		if strings.Contains(body, "203.0.113.10") || strings.Contains(body, "1080") || strings.Contains(body, "upUserA") || strings.Contains(body, "upPassSecretA") {
			t.Fatalf("subscription leaked upstream static proxy credentials:\n%s", body)
		}
		if !strings.Contains(body, "198.51.100.1") || !strings.Contains(body, "25001") {
			t.Fatalf("expected tunnel entry 198.51.100.1:25001 in subscription:\n%s", body)
		}
	}

	// Save a group through the ordinary group API using only static bindings.
	groupReply := callHandlerMuxPOST(t, mux, "/api/v1/subscription/group/save", map[string]interface{}{
		"name": "Static-only", "staticProxyBindingIds": []int64{tunnelBindingID},
	})
	if groupReply.Code != 0 {
		t.Fatalf("static-only group failed: %+v", groupReply)
	}
	staticGroupID := int64(groupReply.Data.(map[string]interface{})["id"].(float64))
	if staticGroupID == group.ID {
		t.Fatal("group save did not create a new group")
	}

	preview := func(groupID int64, fields map[string]interface{}, want int) {
		t.Helper()
		fields["groupIds"] = []int64{groupID}
		reply := callHandlerMuxPOST(t, mux, "/api/v1/subscription/preview", fields)
		if reply.Code != 0 {
			t.Fatalf("preview failed: %+v", reply)
		}
		data := reply.Data.(map[string]interface{})
		if int(data["total"].(float64)) != want || len(data["items"].([]interface{})) != want {
			t.Fatalf("preview fields=%v want %d static nodes, got %v", fields, want, data)
		}
		body, _ := json.Marshal(data)
		for _, forbidden := range []string{sub.UUID, sub.Password, "203.0.113.10", "upUserA", "upPassSecretA"} {
			if strings.Contains(string(body), forbidden) {
				t.Errorf("preview exposed private subscription data: %s", body)
			}
		}
	}
	preview(group.ID, map[string]interface{}{}, 2)
	preview(staticGroupID, map[string]interface{}{"id": sub.ID, "enabled": true}, 1)
	for _, fields := range []map[string]interface{}{
		{"enabled": false}, {"expireTime": now - 1}, {"trafficLimit": 1}, {"maxOnlineIps": 1},
	} {
		preview(group.ID, fields, 0)
	}

	for _, format := range []string{"base64", "clash", "singbox", "surge"} {
		body := fetchSub("/api/v1/open_api/sub/" + sub.Token + "?format=" + format)
		if format == "base64" {
			decoded, err := base64.StdEncoding.DecodeString(body)
			if err != nil {
				t.Fatal(err)
			}
			body = string(decoded)
		}
		for _, forbidden := range []string{"203.0.113.10", "1080", "upUserA", "upPassSecretA"} {
			if strings.Contains(body, forbidden) {
				t.Fatalf("%s group subscription leaked %q: %s", format, forbidden, body)
			}
		}
		if !strings.Contains(body, "198.51.100.1") {
			t.Fatalf("%s group subscription omitted the relay: %s", format, body)
		}
	}

	expectedSubRouteUser := fmt.Sprintf("static-bind-%d-s%d", tunnelBindingID, sub.ID)
	// Render kernel config before rebind: must contain static-out-1 + sub credential.
	payloadBefore, _, err := h.BuildKernelPayloadForStaticProxyTest(xrayKernel)
	if err != nil {
		t.Fatal(err)
	}
	cfgBefore := payloadBefore["files"].([]kernel.File)[0].Content
	if !strings.Contains(cfgBefore, "static-out-1") || !strings.Contains(cfgBefore, expectedSubRouteUser) {
		t.Fatalf("expected static-out-1 and %s in kernel config:\n%s", expectedSubRouteUser, cfgBefore)
	}

	// Hot-rebind tunnelBindingID -> proxyBID.
	rebindReply := callHandlerMuxPOST(t, mux, "/api/v1/static-proxy-binding/rebind", map[string]interface{}{
		"id":            tunnelBindingID,
		"staticProxyId": proxyBID,
	})
	if rebindReply.Code != 0 {
		t.Fatalf("rebind failed: %+v", rebindReply)
	}

	// Subscription output MUST remain identical (zero client update needed).
	base64After := fetchSub(tokenPath + "?format=base64")
	if base64After != base64Before {
		t.Fatalf("expected identical subscription after hot rebind:\nbefore=%s\nafter=%s", base64Before, base64After)
	}

	// Kernel config MUST now route static-bind-2 to static-out-2.
	payloadAfter, _, err := h.BuildKernelPayloadForStaticProxyTest(xrayKernel)
	if err != nil {
		t.Fatal(err)
	}
	cfgAfter := payloadAfter["files"].([]kernel.File)[0].Content
	if !strings.Contains(cfgAfter, "static-out-2") || !strings.Contains(cfgAfter, "203.0.113.20") {
		t.Fatalf("expected rebound proxyB outbound in kernel config:\n%s", cfgAfter)
	}

	// Enable TrafficLimit on CustomerSub -> derived static binding credentials MUST be revoked.
	sub.MaxOnlineIPs = 1
	if err := r.SaveSubscription(sub); err != nil {
		t.Fatal(err)
	}
	preview(group.ID, map[string]interface{}{"id": sub.ID}, 0)
	preview(group.ID, map[string]interface{}{"id": sub.ID, "maxOnlineIps": 0}, 2)
	sub.MaxOnlineIPs = 0
	sub.TrafficLimit = 1024 * 1024
	if err := r.SaveSubscription(sub); err != nil {
		t.Fatal(err)
	}
	payloadLimited, _, err := h.BuildKernelPayloadForStaticProxyTest(xrayKernel)
	if err != nil {
		t.Fatal(err)
	}
	cfgLimited := payloadLimited["files"].([]kernel.File)[0].Content
	if strings.Contains(cfgLimited, expectedSubRouteUser) {
		t.Fatalf("expected limited subscription credential %s revoked from kernel config:\n%s", expectedSubRouteUser, cfgLimited)
	}

	// Unlink the only group on this landing kernel through subscription save.
	empty := &model.NodeGroup{Name: "Unrelated group", SourceAll: 0, CreatedTime: now, UpdatedTime: now}
	if err := r.SaveNodeGroup(empty); err != nil {
		t.Fatal(err)
	}
	beforeSync, err := r.GetStaticProxyKernelSync(xrayKernel.ID)
	if err != nil || beforeSync == nil {
		t.Fatalf("missing initial sync: %v", err)
	}
	saved := callHandlerMuxPOST(t, mux, "/api/v1/subscription/save", map[string]interface{}{
		"id": sub.ID, "name": sub.Name, "kind": sub.Kind, "groupIds": []int64{empty.ID},
	})
	if saved.Code != 0 {
		t.Fatalf("subscription save failed: %+v", saved)
	}
	afterSync, err := r.GetStaticProxyKernelSync(xrayKernel.ID)
	if err != nil || afterSync == nil || afterSync.DesiredRevision <= beforeSync.DesiredRevision || afterSync.DesiredRevision <= afterSync.AppliedRevision {
		t.Fatalf("former landing kernel was not queued for revocation: %+v, %v", afterSync, err)
	}
	payloadUnlinked, _, err := h.BuildKernelPayloadForStaticProxyTest(xrayKernel)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(payloadUnlinked["files"].([]kernel.File)[0].Content, expectedSubRouteUser) {
		t.Fatal("unlinked group credential remains in configuration")
	}

}
