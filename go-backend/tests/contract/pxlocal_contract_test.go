package contract_test

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"go-backend/internal/auth"
)

func TestPxLocalSubscriptionContract(t *testing.T) {
	secret := "contract-jwt-secret"
	router, r := setupContractRouter(t, secret)
	admin, _ := auth.GenerateToken(1, "admin_user", 0, secret)
	node := jsonInt64(seedKernelNode(t, r, "HTTPS forward proxy"))
	// Keep this subscription test independent of GitHub's latest release.
	kernelContractPost(t, router, admin, "/api/v1/kernel/install", `{"nodeId":`+node+`,"kernelType":"singbox","version":"1.14.3"}`)
	create := func(body string) int64 {
		t.Helper()
		out := kernelContractPost(t, router, admin, "/api/v1/inbound/create", `{"nodeId":`+node+`,"kernelType":"singbox",`+body+`}`)
		if out.Code != 0 {
			t.Fatalf("create inbound: %+v", out)
		}
		return int64(out.Data.(map[string]interface{})["id"].(float64))
	}
	https := create(`"name":"HTTPS","protocol":"http","port":2443,"settings":{"username":"owner","password":"synthetic-owner"},"security":{"type":"tls","certMode":"self","sni":"proxy.example.com"}`)
	plain := create(`"name":"HTTP","protocol":"http","port":2080`)
	group := saveNodeGroup(t, router, admin, `{"name":"Proxies","inboundIds":[`+jsonInt64(https)+`,`+jsonInt64(plain)+`]}`)
	groupParam := `"groupIds":[` + jsonInt64(group) + `]`
	out := kernelContractPost(t, router, admin, "/api/v1/subscription/save", `{"name":"Example PxLocal","kind":"share",`+groupParam+`}`)
	if out.Code != 0 {
		t.Fatalf("create subscription: %+v", out)
	}
	view := out.Data.(map[string]interface{})
	id := jsonInt64(int64(view["id"].(float64)))
	path := view["path"].(string) + "?format=pxlocal"
	response := getSub(t, router, path, "PxLocal/1")
	body := response.Body.String()
	if response.Code != http.StatusOK || !strings.HasPrefix(response.Header().Get("Content-Type"), "application/json") ||
		response.Header().Get("Cache-Control") != "no-store" || strings.Contains(body, "synthetic-owner") {
		t.Fatalf("bad PxLocal response: %d %s", response.Code, body)
	}
	var config struct {
		Version      int
		Name         string
		Subscription struct {
			TotalBytes int64 `json:"total_bytes"`
			ExpireTime int64 `json:"expire_time"`
			Interval   int   `json:"update_interval_hours"`
		}
		Nodes []struct {
			Name, Host, SNI, Username, Password string
			Port                                int
			Insecure                            bool
			Protocol                            string
			LineType                            string `json:"line_type"`
		}
	}
	if err := json.Unmarshal([]byte(body), &config); err != nil {
		t.Fatal(err)
	}
	if config.Version != 1 || config.Name != "Example PxLocal" || len(config.Nodes) != 1 {
		t.Fatalf("unexpected PxLocal profile: %s", body)
	}
	p := config.Nodes[0]
	if p.Name != "HTTPS" || p.Host != "203.0.113.10" || p.Port != 2443 || p.SNI != "proxy.example.com" || !p.Insecure ||
		p.Username != "u"+id || p.Password == "" || p.Protocol != "https" || p.LineType != "direct" {
		t.Fatalf("unexpected share node: %+v", p)
	}

	if config.Subscription.TotalBytes != 0 || config.Subscription.ExpireTime != 0 || config.Subscription.Interval != 12 ||
		response.Header().Get("Subscription-Userinfo") != "upload=0; download=0; total=0; expire=0" ||
		response.Header().Get("Profile-Update-Interval") != "12" {
		t.Fatalf("metadata and headers disagree: %+v %v", config.Subscription, response.Header())
	}

	out = kernelContractPost(t, router, admin, "/api/v1/subscription/save", `{"id":`+id+`,"name":"Example PxLocal","kind":"share","enabled":false,`+groupParam+`}`)
	if out.Code != 0 {
		t.Fatalf("disable subscription: %+v", out)
	}
	blocked := getSub(t, router, path, "PxLocal/1")
	if blocked.Code != http.StatusForbidden || strings.Contains(blocked.Body.String(), p.Password) ||
		!strings.Contains(blocked.Body.String(), "订阅已停用") || blocked.Header().Get("Profile-Update-Interval") != "12" {
		t.Fatalf("inactive subscription: %d %s", blocked.Code, blocked.Body.String())
	}
	clash := httptest.NewRequest(http.MethodGet, view["path"].(string)+"?format=clash", nil)
	clash.Header.Set("X-Flyxmesh-Subscription", "1")
	clashResponse := httptest.NewRecorder()
	router.ServeHTTP(clashResponse, clash)
	if clashResponse.Code != http.StatusForbidden || !strings.Contains(clashResponse.Body.String(), "订阅已停用") {
		t.Fatalf("dual-format client did not receive an explicit Clash denial: %d %s", clashResponse.Code, clashResponse.Body.String())
	}

}
