package handler

import (
	"context"
	"encoding/json"
	"os"
	"strings"
	"testing"

	"go-backend/internal/auth"
	"go-backend/internal/kernel"
)

func TestRoutingCheck(t *testing.T) {
	router, _, _, secret := setupUsersTestRouter(t)
	token, err := auth.GenerateToken(1, "admin_user", 0, secret)
	if err != nil {
		t.Fatal(err)
	}
	const api = "/api/v1/subscription/routing/check"
	p := kernel.SubscriptionRouting{Mode: "smart", ParallelDNS: true, IPv6: "compat", Tailscale: true, ClashAPIPort: 9090, IntranetDNS: "192.168.1.1", IntranetDomains: "private-lab.example"}
	req := map[string]any{"routing": p}
	for _, bad := range []map[string]any{{"routing": p, "path": "/tmp/bin"}, {"routing": p, "config": "injected"}, {"profileId": 555}, {"routing": kernel.SubscriptionRouting{Mode: "gfw"}}} {
		if got := postJSON(t, router, token, api, bad); got.Code == 0 {
			t.Errorf("accepted invalid request %+v", bad)
		}
	}
	run := func(want string) {
		t.Helper()
		got := postJSON(t, router, token, api, req)
		raw, _ := json.Marshal(got.Data)
		if got.Code != 0 || strings.Contains(string(raw), "private-lab.example") || strings.Contains(string(raw), "192.168.1.1") {
			t.Fatalf("check failed or returned profile content: %+v", got)
		}
		items := got.Data.(map[string]any)["results"].([]any)
		if len(items) != 2 {
			t.Fatal("expected both formats")
		}
		for _, row := range items {
			if row.(map[string]any)["status"] != want {
				t.Errorf("wanted %s: %s", want, raw)
			}
		}
	}
	// Optional integration run with both locally installed official tools.
	if os.Getenv("FLYX_CHECK_NATIVE_TEST") == "1" {
		run("passed")
	}
	t.Setenv("PATH", t.TempDir())
	run("structural")
	if got := postJSON(t, router, "", api, req); got.Code == 0 {
		t.Error("check allowed without auth")
	}
	if status, _ := runRoutingCheck(context.Background(), "singbox", "not-json", false); status != "failed" {
		t.Error("skipped even basic validation")
	}
	if a, b := routingControllerSecret("first"), routingControllerSecret("second"); a == b || a != routingControllerSecret("first") || strings.Contains(a, "first") {
		t.Error("controller secret not independent")
	}
}
