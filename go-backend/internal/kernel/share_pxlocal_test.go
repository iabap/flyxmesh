package kernel

import (
	"encoding/json"
	"net/url"
	"strings"
	"testing"
)

func TestSingboxHTTPSInbound(t *testing.T) {
	for _, tc := range []struct{ mode, field string }{
		{CertModeSelf, "certificate"}, {CertModeFile, "certificate_path"}, {CertModeACME, "certificate_provider"},
	} {
		t.Run(tc.mode, func(t *testing.T) {
			in := Inbound{ID: 1, Protocol: ProtocolHTTP, Port: 8443, Transport: Transport{Type: TransportTCP},
				Settings: Settings{Username: "owner", Password: "synthetic-owner"},
				Security: Security{Type: SecurityTLS, SNI: "proxy.example.com", CertMode: tc.mode,
					CertFile: "/test/fullchain.pem", KeyFile: "/test/key.pem", ALPN: []string{"h2"}},
				Users: []User{{ID: 12, Password: "synthetic-user-12"}, {ID: 13, Password: "synthetic-user-13"}},
			}
			if err := Normalize(TypeSingbox, &in); err != nil {
				t.Fatal(err)
			}
			// Render the complete file so the certificate provider and users
			// exercise the same path as the node agent.
			artifact, err := Render(TypeSingbox, []Inbound{in})
			if err != nil {
				t.Fatal(err)
			}
			var config struct {
				Inbounds []struct {
					Type  string
					Users []struct{ Username, Password string }
					TLS   map[string]json.RawMessage
				}
				Providers []map[string]json.RawMessage `json:"certificate_providers"`
			}
			if err := json.Unmarshal([]byte(artifact.Files[0].Content), &config); err != nil {
				t.Fatal(err)
			}
			result := config.Inbounds[0]
			if result.Type != "http" || string(result.TLS["enabled"]) != "true" ||
				string(result.TLS["server_name"]) != `"proxy.example.com"` ||
				!strings.Contains(string(result.TLS["alpn"]), `"http/1.1"`) || result.TLS[tc.field] == nil {
				t.Fatalf("invalid inbound TLS: %s", artifact.Files[0].Content)
			}
			if len(result.Users) != 3 || result.Users[0].Username != "owner" ||
				result.Users[1].Username != "u12" || result.Users[1].Password != "synthetic-user-12" ||
				result.Users[2].Username != "u13" || result.Users[2].Password != "synthetic-user-13" {
				t.Fatalf("invalid HTTP users: %+v", result.Users)
			}
			if tc.mode == CertModeACME && (len(config.Providers) != 1 || string(config.Providers[0]["tag"]) != string(result.TLS[tc.field])) {
				t.Fatalf("inbound certificate provider missing: %+v", config.Providers)
			}
		})
	}
}

func TestPxLocalExport(t *testing.T) {
	in := Inbound{Protocol: ProtocolHTTP, Settings: Settings{Username: "owner", Password: "synthetic-owner"},
		Security: Security{Type: SecurityTLS, SNI: "proxy.example.com", CertMode: CertModeSelf}}
	relay := Endpoint{Name: "Relay", Host: "[2001:db8::7]", Port: 2443, RelayID: 4, Inbound: in.ForUser(User{ID: 16, Password: "synthetic-user"})}
	endpoints := []Endpoint{
		relay,
		{Name: "Imported", SourceID: 8, Host: "import.example.com", Port: 443, Proxy: Proxy{"type": "http", "tls": true, "servername": "tls.example.com", "username": "test", "password": "sample"}},
		{Name: "Imported relay", StaticProxyBindingID: 9, Host: "relay.example.com", Port: 2443, Proxy: Proxy{"type": "http", "tls": true, "server": "original.example.com"}},
		{Name: "Plain", Host: "http.example.com", Port: 8080, Inbound: Inbound{Protocol: ProtocolHTTP}},
		{Name: "Trojan", Host: "proxy.example.com", Port: 443, Inbound: Inbound{Protocol: ProtocolTrojan, Security: in.Security}},
		{Name: "Chain", Host: "chain.example.com", Port: 443, Inbound: in, ChainRole: ChainRoleLanding},
	}
	body, contentType, err := Subscription(FormatPxLocal, endpoints, SubOptions{
		ProfileName: "Example", Prefix: "Test ",
		PxLocalSubscription: &PxLocalSubscription{UploadBytes: 100, DownloadBytes: 200, TotalBytes: 500,
			ExpireTime: 2000000000, UpdateIntervalHours: 12, Notices: []string{"Example notice"}},
	})
	if err != nil || !strings.HasPrefix(contentType, "application/json") {
		t.Fatalf("%s %v", contentType, err)
	}
	var exported struct {
		Version      int
		Name         string
		Nodes        []pxLocalNode
		Subscription *PxLocalSubscription
	}
	if err := json.Unmarshal([]byte(body), &exported); err != nil {
		t.Fatal(err)
	}
	want := pxLocalNode{Protocol: "https", LineType: "relay", Name: "Test Relay", Host: "2001:db8::7", Port: 2443, SNI: "proxy.example.com",
		Username: "u16", Password: "synthetic-user", Insecure: true}
	if exported.Version != 1 || exported.Name != "Example" || len(exported.Nodes) != 3 ||
		exported.Nodes[0] != want || exported.Nodes[1].SNI != "tls.example.com" || exported.Nodes[1].Insecure ||
		exported.Nodes[1].LineType != "subscription_source" || exported.Nodes[2].SNI != "original.example.com" ||
		exported.Nodes[2].LineType != "static_proxy" {
		t.Fatalf("unexpected export: %s", body)
	}

	metadata := exported.Subscription
	if metadata == nil || metadata.UploadBytes != 100 || metadata.DownloadBytes != 200 || metadata.TotalBytes != 500 ||
		metadata.ExpireTime != 2000000000 || metadata.UpdateIntervalHours != 12 || len(metadata.Notices) != 1 {
		t.Fatalf("unexpected metadata: %s", body)
	}

	uri, ok := ShareURI(relay)
	parsed, err := url.Parse(uri)
	if !ok || err != nil || parsed.Scheme != "https" || parsed.Host != "[2001:db8::7]:2443" ||
		parsed.Query().Get("sni") != want.SNI || parsed.Query().Get("insecure") != "1" ||
		parsed.User.Username() != want.Username {
		t.Fatalf("unexpected HTTPS share link: %q (%v)", uri, err)
	}
	empty, _, err := Subscription(FormatPxLocal, endpoints[3:5], SubOptions{})
	if err != nil || !strings.Contains(empty, `"nodes": []`) || strings.Contains(empty, `"subscription"`) {
		t.Fatalf("expected an empty node array, got %s (%v)", empty, err)
	}
}
