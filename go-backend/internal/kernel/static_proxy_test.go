package kernel

import (
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"
)

func TestZeroBindingsRegressionByteIdentical(t *testing.T) {
	in := Inbound{
		ID:       10,
		Protocol: ProtocolVLESS,
		Listen:   "::",
		Port:     443,
		Settings: Settings{UUID: "11111111-1111-4111-8111-111111111111", Flow: "xtls-rprx-vision"},
		Transport: Transport{
			Type: TransportTCP,
		},
		Security: Security{
			Type:              SecurityReality,
			SNI:               "example.com",
			RealityDest:       "example.com:443",
			RealityPrivateKey: "priv",
			RealityShortIDs:   []string{"0123456789abcdef"},
		},
		OutboundIPStrategy: OutboundIPv4Only,
	}

	expectedSHA256 := map[string]string{
		TypeXray:    "532bc5819128ed812dd2faae498d111d5d2d8175a0aa2537e56a764aef392484",
		TypeSingbox: "7178ff7e6fa153f832e1cf40071a240a87e7ea7f813e75f410ddbc3b9898be64",
	}
	for _, kt := range []string{TypeXray, TypeSingbox} {
		rendered, err := RenderWith(kt, []Inbound{in}, RenderOptions{StaticProxyBindings: []StaticProxyKernelBinding{}})
		if err != nil {
			t.Fatalf("%s RenderWith failed: %v", kt, err)
		}
		digest := rendered.Hash
		if digest != expectedSHA256[kt] {
			t.Fatalf("%s zero-binding output changed: got SHA-256 %s, want %s", kt, digest, expectedSHA256[kt])
		}
	}
}

func TestXrayStaticProxyInjectionDedupUDPAndPriority(t *testing.T) {
	in := Inbound{
		ID:       42,
		Protocol: ProtocolVLESS,
		Listen:   "::",
		Port:     443,
		Settings: Settings{UUID: "00000000-0000-4000-8000-000000000000"},
		Transport: Transport{
			Type: TransportTCP,
		},
		Security: Security{Type: SecurityNone},
		Split: []SplitRule{
			{Domains: []string{"example.org"}, Action: SplitDirect},
		},
		OutboundIPStrategy: OutboundIPv4Only,
	}
	bindings := []StaticProxyKernelBinding{
		{
			BindingID: 7,
			InboundID: 42,
			Outbound: StaticProxyOutbound{
				ProxyID:    12,
				Protocol:   "socks5",
				Host:       "198.51.100.12",
				Port:       1080,
				Username:   "spu",
				Password:   "spp",
				UDPEnabled: false,
			},
			Credentials: []StaticProxyCredential{
				{UUID: "2bec9cbe-c582-42dd-ae65-d0917e4d90ae", RouteUser: "static-bind-7"},
				{UUID: "3bec9cbe-c582-42dd-ae65-d0917e4d90ae", RouteUser: "static-bind-7-s1"},
			},
		},
		{
			BindingID: 8,
			InboundID: 42,
			Outbound: StaticProxyOutbound{
				ProxyID:    12,
				Protocol:   "socks5",
				Host:       "198.51.100.12",
				Port:       1080,
				Username:   "spu",
				Password:   "spp",
				UDPEnabled: false,
			},
			Credentials: []StaticProxyCredential{
				{UUID: "4bec9cbe-c582-42dd-ae65-d0917e4d90ae", RouteUser: "static-bind-8"},
			},
		},
	}

	r, err := RenderWith(TypeXray, []Inbound{in}, RenderOptions{StaticProxyBindings: bindings})
	if err != nil {
		t.Fatal(err)
	}
	var cfg map[string]interface{}
	if err := json.Unmarshal([]byte(r.Files[0].Content), &cfg); err != nil {
		t.Fatal(err)
	}

	// Outbound static-out-12-in-42 must be deduplicated (appear exactly once).
	outbounds := cfg["outbounds"].([]interface{})
	staticOutCount := 0
	for _, raw := range outbounds {
		ob := raw.(map[string]interface{})
		if ob["tag"] == "static-out-12-in-42" {
			staticOutCount++
		}
	}
	if staticOutCount != 1 {
		t.Fatalf("expected static-out-12-in-42 once, got %d", staticOutCount)
	}

	// Clients should include primary + 3 static binding credentials = 4 clients.
	inb := cfg["inbounds"].([]interface{})[0].(map[string]interface{})
	clients := inb["settings"].(map[string]interface{})["clients"].([]interface{})
	if len(clients) != 4 {
		t.Fatalf("expected 4 clients, got %d", len(clients))
	}

	routing := cfg["routing"].(map[string]interface{})
	if routing["domainStrategy"] != "IPIfNonMatch" {
		t.Fatalf("expected routing.domainStrategy=IPIfNonMatch, got %v", routing["domainStrategy"])
	}
	rules := routing["rules"].([]interface{})
	firstRule := rules[0].(map[string]interface{})
	secondRule := rules[1].(map[string]interface{})
	if firstRule["network"] != "udp" || firstRule["outboundTag"] != "block" {
		t.Fatalf("expected UDP block rule first, got %+v", firstRule)
	}
	if secondRule["outboundTag"] != "static-out-12-in-42" {
		t.Fatalf("expected static-out-12-in-42 rule second, got %+v", secondRule)
	}
}

func TestSingboxStaticProxyInjectionAndUDPRules(t *testing.T) {
	in := Inbound{
		ID:        42,
		Protocol:  ProtocolTrojan,
		Listen:    "::",
		Port:      443,
		Settings:  Settings{Password: "base-trojan-pass"},
		Transport: Transport{Type: TransportTCP},
		Security:  Security{Type: SecurityNone},
		Split: []SplitRule{
			{Categories: []string{"openai"}, Action: SplitDirect},
		},
	}
	bindings := []StaticProxyKernelBinding{
		{
			BindingID: 7,
			InboundID: 42,
			Outbound: StaticProxyOutbound{
				ProxyID:    15,
				Protocol:   "http",
				Host:       "198.51.100.15",
				Port:       8080,
				Username:   "hu",
				Password:   "hp",
				UDPEnabled: true, // HTTP must still reject UDP
			},
			Credentials: []StaticProxyCredential{
				{Password: "bind-pass-7", RouteUser: "static-bind-7"},
			},
		},
	}
	r, err := RenderWith(TypeSingbox, []Inbound{in}, RenderOptions{StaticProxyBindings: bindings})
	if err != nil {
		t.Fatal(err)
	}
	var cfg map[string]interface{}
	if err := json.Unmarshal([]byte(r.Files[0].Content), &cfg); err != nil {
		t.Fatal(err)
	}
	route := cfg["route"].(map[string]interface{})
	rules := route["rules"].([]interface{})
	// Split rules require sniff first, then static UDP reject, then static route.
	if rules[0].(map[string]interface{})["action"] != "sniff" {
		t.Fatalf("expected sniff rule at index 0, got %+v", rules[0])
	}
	if rules[1].(map[string]interface{})["action"] != "reject" || rules[1].(map[string]interface{})["network"] != "udp" {
		t.Fatalf("expected UDP reject rule at index 1, got %+v", rules[1])
	}
	if rules[2].(map[string]interface{})["outbound"] != "static-out-15" {
		t.Fatalf("expected static-out-15 route at index 2, got %+v", rules[2])
	}
}

func TestStaticProxySubscriptionPipelineAndSecretRedaction(t *testing.T) {
	baseIn := Inbound{
		ID:       1,
		Protocol: ProtocolVLESS,
		Port:     443,
		Transport: Transport{
			Type: TransportTCP,
		},
		Security: Security{
			Type: SecurityTLS,
			SNI:  "entry.example.com",
		},
	}
	in1 := ApplyStaticProxyCredential(baseIn, StaticProxyCredential{UUID: "11111111-1111-4111-8111-111111111111", RouteUser: "static-bind-1"})
	in2 := ApplyStaticProxyCredential(baseIn, StaticProxyCredential{UUID: "22222222-2222-4222-8222-222222222222", RouteUser: "static-bind-2"})

	eps := []Endpoint{
		{
			Name:                 "HK Relay -> Static 1",
			Host:                 "relay.example.com",
			Port:                 20001,
			Inbound:              in1,
			Direct:               false,
			RelayID:              9,
			StaticProxyBindingID: 1,
		},
		{
			Name:                 "Direct Node -> Static 2",
			Host:                 "relay.example.com",
			Port:                 20001,
			Inbound:              in2,
			Direct:               true,
			StaticProxyBindingID: 2,
		},
	}

	out := ApplySubOptions(eps, SubOptions{
		Lines:           "prefer_relay",
		Dedupe:          true,
		ChainLanding:    "Static",
		ChainRelay:      "Relay",
		ChainLandingOwn: true,
	})
	if len(out) != 2 {
		t.Fatalf("expected both static bindings preserved through prefer_relay and dedupe, got %d", len(out))
	}
	for _, e := range out {
		if e.ChainRole != "" {
			t.Fatalf("static proxy endpoint must not get client ChainRole, got %q", e.ChainRole)
		}
	}

	b64, _, err := Subscription(FormatBase64, out, SubOptions{})
	if err != nil {
		t.Fatal(err)
	}
	decoded, err := base64.StdEncoding.DecodeString(b64)
	if err != nil {
		t.Fatal(err)
	}
	text := string(decoded)
	if !strings.Contains(text, "11111111-1111-4111-8111-111111111111") || !strings.Contains(text, "22222222-2222-4222-8222-222222222222") {
		t.Fatalf("expected per-binding UUIDs in base64 subscription, got %s", text)
	}
	if strings.Contains(text, "198.51.100") || strings.Contains(text, "spuser") {
		t.Fatalf("subscription leaked upstream info: %s", text)
	}
}

func TestStaticProxyRoutingRespectsDenyAndSocketFamily(t *testing.T) {
	in := Inbound{
		ID: 42, Protocol: ProtocolVLESS, Listen: "::", Port: 443,
		Settings:  Settings{UUID: "00000000-0000-4000-8000-000000000000"},
		Transport: Transport{Type: TransportTCP}, Security: Security{Type: SecurityNone},
		Split: []SplitRule{
			{Domains: []string{"allow.example"}, Action: SplitDirect},
			{Domains: []string{"deny.example"}, Action: SplitBlock},
		},
		OutboundIPStrategy: OutboundIPv4Only,
	}
	opts := RenderOptions{StaticProxyBindings: []StaticProxyKernelBinding{{
		BindingID: 7, InboundID: in.ID,
		Outbound:    StaticProxyOutbound{ProxyID: 12, Protocol: "socks5", Host: "proxy.example", Port: 1080},
		Credentials: []StaticProxyCredential{{UUID: "2bec9cbe-c582-42dd-ae65-d0917e4d90ae", RouteUser: "static-bind-7"}},
	}}}
	for _, kt := range []string{TypeXray, TypeSingbox} {
		rendered, err := RenderWith(kt, []Inbound{in}, opts)
		if err != nil {
			t.Fatal(err)
		}
		var config obj
		if err := json.Unmarshal([]byte(rendered.Files[0].Content), &config); err != nil {
			t.Fatal(err)
		}
		routeKey, userKey, outboundKey, policyKey := "route", "auth_user", "outbound", "inet4_bind_address"
		if kt == TypeXray {
			routeKey, userKey, outboundKey, policyKey = "routing", "user", "outboundTag", "sendThrough"
		}
		const tag = "static-out-12-in-42"
		found := false
		for _, raw := range config["outbounds"].([]interface{}) {
			outbound := raw.(obj)
			if outbound["tag"] == tag {
				found = true
				if outbound[policyKey] != "0.0.0.0" {
					t.Fatalf("%s static outbound lacks IPv4 binding: %+v", kt, outbound)
				}
			}
		}
		if !found {
			t.Fatalf("%s static outbound missing", kt)
		}
		sawDeny, sawRoute := false, false
		for _, raw := range config[routeKey].(obj)["rules"].([]interface{}) {
			rule := raw.(obj)
			if rule[userKey] == nil {
				continue
			}
			encoded, _ := json.Marshal(rule)
			if strings.Contains(string(encoded), "deny.example") {
				sawDeny = true
			}
			if rule[outboundKey] == tag {
				sawRoute = true
				if !sawDeny {
					t.Fatalf("%s static route precedes the explicit deny: %s", kt, rendered.Files[0].Content)
				}
			}
		}
		if !sawRoute {
			t.Fatalf("%s static route missing", kt)
		}
	}
}
