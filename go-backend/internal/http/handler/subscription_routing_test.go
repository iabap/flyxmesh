package handler

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"

	"go-backend/internal/auth"
	"go-backend/internal/kernel"
	"go-backend/internal/store/model"
)

func TestSubscriptionRoutingRoundTrip(t *testing.T) {
	router, h, repository, secret := setupUsersTestRouter(t)
	token, err := auth.GenerateToken(1, "admin_user", 0, secret)
	if err != nil {
		t.Fatal(err)
	}
	const prefix = "/api/v1/subscription/"
	routing := &kernel.SubscriptionRouting{
		Mode: "smart", Services: map[string]string{"github": "auto"},
		Direct: "# office\ncorp.example", Proxy: "api.corp.example", Reject: "ads.example",
		LocalDNS: "ali", RemoteDNS: "quad9", ProxyIPv4Only: true, ResolveCN: true,
	}
	// The rule check is authenticated but does not require a subscription
	// or any nodes, and will not fetch the requested host.
	for destination, want := range map[string]string{"img14.360buyimg.com": "DIRECT", "v3.douyinvod.com": "DIRECT",
		"API.CORP.EXAMPLE.": "节点选择", "ads.example": "REJECT", "github.com": "GitHub"} {
		body := map[string]any{"routing": routing, "destination": destination}
		got := postJSON(t, router, token, prefix+"routing/preview", body)
		data, ok := got.Data.(map[string]any)
		if got.Code != 0 || !ok || data["target"] != want || data["conditional"] == true {
			t.Errorf("preview %s: %+v", destination, got)
		}
	}
	for _, test := range []struct{ token, destination string }{{"", "jd.com"}, {token, "https://jd.com"}, {token, "10.0.0.1/24"}} {
		got := postJSON(t, router, test.token, prefix+"routing/preview", map[string]any{"routing": routing, "destination": test.destination})
		if got.Code == 0 {
			t.Error("accepted unauthenticated or invalid preview")
		}
	}

	node := seedRelayTargetNode(t, repository, "routing", "203.0.113.1")
	xray := seedChainKernel(t, repository, node, kernel.TypeXray)
	seedChainInbound(t, repository, xray, "香港 01", kernel.Inbound{
		Protocol: kernel.ProtocolShadowsocks, Port: 8388, Settings: kernel.Settings{Method: "aes-128-gcm", Password: "owner"},
	}, 0)
	group := model.NodeGroup{Name: "routing", SourceAll: 1}
	if err := repository.SaveNodeGroup(&group); err != nil {
		t.Fatal(err)
	}
	req := subscriptionRequest{Name: "routing", GroupIDs: []int64{group.ID}, Options: subPipeline{Rules: true, RuleGroups: []string{"apple"}, Routing: routing}}
	save := func() subscriptionView {
		t.Helper()
		res := postJSON(t, router, token, prefix+"save", req)
		b, err := json.Marshal(res.Data)
		var view subscriptionView
		if err != nil || res.Code != 0 || json.Unmarshal(b, &view) != nil || view.ID == 0 || view.Token == "" {
			t.Fatalf("save failed: %s (%v)", res.Msg, err)
		}
		return view
	}
	saved := save()
	req.ID = saved.ID
	if !reflect.DeepEqual(saved.Options.Routing, routing) || strings.Join(saved.Options.RuleGroups, ",") != "apple" {
		t.Fatalf("options changed after save: %+v", saved.Options)
	}
	list := postJSON(t, router, token, prefix+"list", nil)
	var data struct {
		Items           []subscriptionView
		RoutingServices []kernel.RuleGroup
	}
	b, _ := json.Marshal(list.Data)
	if err := json.Unmarshal(b, &data); list.Code != 0 || err != nil || !reflect.DeepEqual(data.RoutingServices, kernel.RoutingServices()) {
		t.Fatalf("list missing service catalog: %s (%v)", list.Msg, err)
	}
	var persisted *kernel.SubscriptionRouting
	for _, item := range data.Items {
		if item.ID == saved.ID {
			persisted = item.Options.Routing
		}
	}
	if !reflect.DeepEqual(persisted, routing) {
		t.Fatalf("saved routing did not round-trip: %+v", persisted)
	}
	fetch := func(format string) string {
		t.Helper()
		rec := httptest.NewRecorder()
		h.openSubscription(rec, httptest.NewRequest(http.MethodGet, "/api/v1/open_api/sub/"+saved.Token+"?format="+format, nil))
		if rec.Code != http.StatusOK {
			t.Fatalf("fetch %s: %d", format, rec.Code)
		}
		return rec.Body.String()
	}
	bad := *routing
	bad.Proxy = "corp.example"
	req.Options.Routing = &bad
	for _, path := range []string{"preview", "save"} {
		if got := postJSON(t, router, token, prefix+path, req); got.Code == 0 || !strings.Contains(got.Msg, "corp.example") {
			t.Errorf("%s did not reject conflicting lists: %v", path, got.Msg)
		}
	}
	for _, format := range []string{"clash", "singbox", "surge"} {
		body := fetch(format)
		for _, value := range []string{"360buyimg.com", "douyinvod.com", "api.corp.example", "ads.example", "GitHub"} {
			if !strings.Contains(body, value) {
				t.Errorf("%s missing %s", format, value)
			}
		}
		if strings.Contains(body, "苹果服务") || strings.Contains(body, "# office") {
			t.Errorf("%s leaked inactive rules or comments", format)
		}
	}
	req.Options.Routing = nil
	if next := save(); next.Token != saved.Token || next.Options.Routing != nil {
		t.Fatal("switching to classic changed the link or kept smart routing")
	}
	if profile := fetch("clash"); !strings.Contains(profile, "苹果服务") || !strings.Contains(profile, "MATCH,漏网之鱼") || strings.Contains(profile, "douyinvod.com") {
		t.Fatal("classic rule groups were not restored")
	}
}
