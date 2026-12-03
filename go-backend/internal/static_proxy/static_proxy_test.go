package static_proxy

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strconv"
	"strings"
	"testing"

	"go-backend/internal/kernel"
	"go-backend/internal/store/model"
)

func TestParseImportLinesFormatsAndMasking(t *testing.T) {
	text := strings.Join([]string{
		"# comment line",
		"198.51.100.10:1080:userA:pass:with:colon|US Residential 1",
		"socks5://enc%40user:p%40ss%231@203.0.113.20:1080#JP%20ISP",
		"http://[2001:db8::1]:8080",
		"[2001:db8::2]:1080:v6user:v6pass",
		"198.51.100.10:1080:userA:pass2|Duplicate Host+Port+User",
		"badline-no-port",
		"https://198.51.100.30:443",
	}, "\n")

	res := ParseImportLines(text, ImportOptions{
		DefaultProtocol: "socks5",
		RemarkSeparator: "|",
	})
	if res.TotalCount != 7 {
		t.Fatalf("expected 7 total lines, got %d", res.TotalCount)
	}
	if res.ValidCount != 4 || res.InvalidCount != 3 {
		t.Fatalf("unexpected counts valid=%d invalid=%d items=%+v", res.ValidCount, res.InvalidCount, res.Items)
	}

	first := res.Items[0]
	if first.Protocol != model.StaticProxyProtocolSOCKS5 || first.Host != "198.51.100.10" || first.Port != 1080 {
		t.Fatalf("unexpected first item: %+v", first)
	}
	if first.Username != "userA" || first.Password != "pass:with:colon" || !first.HasPassword {
		t.Fatalf("expected colon password preserved internally: %+v", first)
	}
	if first.Name != "US Residential 1" {
		t.Fatalf("expected remark name, got %q", first.Name)
	}
	if strings.Contains(first.RawMasked, "pass:with:colon") {
		t.Fatalf("rawMasked leaked password: %q", first.RawMasked)
	}
	previewJSON, _ := json.Marshal(res)
	if strings.Contains(string(previewJSON), "pass:with:colon") || strings.Contains(string(previewJSON), "v6pass") {
		t.Fatalf("import preview JSON leaked plaintext password: %s", string(previewJSON))
	}

	second := res.Items[1]
	if second.Username != "enc@user" || second.Password != "p@ss#1" {
		t.Fatalf("expected percent-decoded credentials, got user=%q pass=%q", second.Username, second.Password)
	}
	if second.Host != "203.0.113.20" || second.Port != 1080 {
		t.Fatalf("unexpected second endpoint: %+v", second)
	}

	third := res.Items[2]
	if third.Protocol != model.StaticProxyProtocolHTTP || third.Host != "2001:db8::1" || third.Port != 8080 {
		t.Fatalf("unexpected IPv6 HTTP item: %+v", third)
	}

	fourth := res.Items[3]
	if fourth.Host != "2001:db8::2" || fourth.Port != 1080 || fourth.Username != "v6user" || fourth.Password != "v6pass" {
		t.Fatalf("unexpected IPv6 delimited item: %+v", fourth)
	}

	if res.Items[4].ErrorCode != "duplicate_in_batch" {
		t.Fatalf("expected duplicate_in_batch, got %+v", res.Items[4])
	}
	if res.Items[5].ErrorCode != "missing_host_or_port" {
		t.Fatalf("expected missing_host_or_port, got %+v", res.Items[5])
	}
	if res.Items[6].ErrorCode != "unsupported_protocol" {
		t.Fatalf("expected unsupported_protocol, got %+v", res.Items[6])
	}
}

func TestSecretBoxDeriveAndSanitize(t *testing.T) {
	box, err := NewSecretBox("super-secret-jwt-key")
	if err != nil {
		t.Fatal(err)
	}
	enc, err := box.Encrypt("p@ssword-123")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(enc, "v1:") || strings.Contains(enc, "p@ssword-123") {
		t.Fatalf("unexpected ciphertext: %q", enc)
	}
	dec, err := box.Decrypt(enc)
	if err != nil || dec != "p@ssword-123" {
		t.Fatalf("decrypt mismatch: %q, err=%v", dec, err)
	}

	u1, p1 := DeriveSubscriptionCredential("bind-secret", 1, "sub-uuid-1", "sub-pass-1")
	u2, p2 := DeriveSubscriptionCredential("bind-secret", 2, "sub-uuid-2", "sub-pass-2")
	u1Again, p1Again := DeriveSubscriptionCredential("bind-secret", 1, "sub-uuid-1", "sub-pass-1")
	if u1 != u1Again || p1 != p1Again {
		t.Fatal("derived subscription credential must be deterministic")
	}
	if u1 == u2 || p1 == p2 {
		t.Fatal("different subscriptions must receive distinct derived credentials")
	}

	sanitized := SanitizeMessage("dial tcp 198.51.100.9:1080 failed for alice:secret99", "198.51.100.9", "alice", "secret99")
	if strings.Contains(sanitized, "198.51.100.9") || strings.Contains(sanitized, "alice") || strings.Contains(sanitized, "secret99") {
		t.Fatalf("sanitized message still leaks sensitive data: %q", sanitized)
	}
}

func TestProbeSOCKS5AndHTTPConnectMockProxies(t *testing.T) {
	prev := AllowPrivateProbeTargetsForTesting
	AllowPrivateProbeTargetsForTesting = true
	defer func() { AllowPrivateProbeTargetsForTesting = prev }()

	echoSrv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ip":"203.0.113.77"}`))
	}))
	defer echoSrv.Close()

	// Start a mock SOCKS5 server requiring user/pass and ATYP=0x03 remote DNS.
	socksLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer socksLn.Close()

	var sawDomainATYP bool
	go func() {
		for {
			c, err := socksLn.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				buf := make([]byte, 260)
				n, err := conn.Read(buf)
				if err != nil || n < 3 || buf[0] != 0x05 {
					return
				}
				_, _ = conn.Write([]byte{0x05, 0x02})
				// Read RFC1929 auth
				auth := make([]byte, 512)
				an, err := conn.Read(auth)
				if err != nil || an < 5 || auth[0] != 0x01 {
					return
				}
				ulen := int(auth[1])
				user := string(auth[2 : 2+ulen])
				plen := int(auth[2+ulen])
				pass := string(auth[3+ulen : 3+ulen+plen])
				if user != "spuser" || pass != "sppass" {
					_, _ = conn.Write([]byte{0x01, 0x01})
					return
				}
				_, _ = conn.Write([]byte{0x01, 0x00})

				reqHdr := make([]byte, 4)
				if _, err := io.ReadFull(conn, reqHdr); err != nil || reqHdr[1] != 0x01 {
					return
				}
				if reqHdr[3] != 0x03 {
					return
				}
				sawDomainATYP = true
				dlen := make([]byte, 1)
				_, _ = io.ReadFull(conn, dlen)
				dest := make([]byte, int(dlen[0])+2)
				_, _ = io.ReadFull(conn, dest)
				host := string(dest[:len(dest)-2])
				port := int(dest[len(dest)-2])<<8 | int(dest[len(dest)-1])

				up, err := net.Dial("tcp", net.JoinHostPort(host, strconv.Itoa(port)))
				if err != nil {
					_, _ = conn.Write([]byte{0x05, 0x04, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
					return
				}
				defer up.Close()
				_, _ = conn.Write([]byte{0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0})
				go func() { _, _ = io.Copy(up, conn) }()
				_, _ = io.Copy(conn, up)
			}(c)
		}
	}()

	socksPort := socksLn.Addr().(*net.TCPAddr).Port
	res := ProbeProxy(context.Background(), ProbeTarget{
		ID:       1,
		Protocol: model.StaticProxyProtocolSOCKS5,
		Host:     "127.0.0.1",
		Port:     socksPort,
		Username: "spuser",
		Password: "sppass",
		Revision: 1,
	}, []string{echoSrv.URL})
	if !res.OK || res.ExitIP != "203.0.113.77" || !sawDomainATYP {
		t.Fatalf("expected SOCKS5 probe success with ATYP=0x03, got %+v (sawDomain=%v)", res, sawDomainATYP)
	}

	badAuth := ProbeProxy(context.Background(), ProbeTarget{
		ID:       1,
		Protocol: model.StaticProxyProtocolSOCKS5,
		Host:     "127.0.0.1",
		Port:     socksPort,
		Username: "spuser",
		Password: "wrong",
		Revision: 1,
	}, []string{echoSrv.URL})
	if badAuth.OK || badAuth.ErrorCode != "auth_failed" {
		t.Fatalf("expected auth_failed, got %+v", badAuth)
	}

	// Start a mock HTTP CONNECT proxy.
	httpLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer httpLn.Close()
	go func() {
		for {
			c, err := httpLn.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				br := bufio.NewReader(conn)
				req, err := http.ReadRequest(br)
				if err != nil || req.Method != http.MethodConnect {
					return
				}
				expectedAuth := "Basic " + base64.StdEncoding.EncodeToString([]byte("huser:hpass"))
				if req.Header.Get("Proxy-Authorization") != expectedAuth {
					_, _ = conn.Write([]byte("HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n"))
					return
				}
				up, err := net.Dial("tcp", req.Host)
				if err != nil {
					_, _ = conn.Write([]byte("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n"))
					return
				}
				defer up.Close()
				_, _ = conn.Write([]byte("HTTP/1.1 200 Connection Established\r\n\r\n"))
				go func() { _, _ = io.Copy(up, br) }()
				_, _ = io.Copy(conn, up)
			}(c)
		}
	}()

	httpPort := httpLn.Addr().(*net.TCPAddr).Port
	httpRes := ProbeProxy(context.Background(), ProbeTarget{
		ID:       2,
		Protocol: model.StaticProxyProtocolHTTP,
		Host:     "127.0.0.1",
		Port:     httpPort,
		Username: "huser",
		Password: "hpass",
		Revision: 1,
	}, []string{echoSrv.URL})
	if !httpRes.OK || httpRes.ExitIP != "203.0.113.77" {
		t.Fatalf("expected HTTP CONNECT probe success, got %+v", httpRes)
	}
}

func TestImportMasksLiteralAtAndMalformedCredentials(t *testing.T) {
	preview := ParseImportLines("socks5://alice:pin@hidden-suffix@8.8.8.8:1080\nhttp://bob:bad@private-suffix@%%%", ImportOptions{})
	if preview.ValidCount != 1 || preview.Items[0].Password != "pin@hidden-suffix" ||
		preview.Items[0].Name != "Static-Proxy-1" || preview.Items[1].Line != 2 || preview.Items[1].ErrorCode != "invalid_uri" {
		t.Fatalf("unexpected import result: %+v", preview)
	}
	raw, err := json.Marshal(preview)
	if err != nil {
		t.Fatal(err)
	}
	for _, secret := range []string{"hidden-suffix", "private-suffix"} {
		if strings.Contains(string(raw), secret) {
			t.Fatalf("preview leaked %q", secret)
		}
	}
}

func TestStaticProxyProbeBlocksNonPublicAddresses(t *testing.T) {
	for _, host := range []string{"0.1.2.3", "100.64.1.1", "192.0.0.9", "192.0.2.1", "192.88.99.1",
		"198.18.0.1", "198.51.100.1", "203.0.113.1", "224.1.1.1", "240.0.0.1", "::ffff:8.8.8.8",
		"64:ff9b::808:808", "2001::1234", "2002:808:808::1", "2001:db8::1", "3fff::1", "fc00::1"} {
		if !isDisallowedProbeIP(netip.MustParseAddr(host)) {
			t.Errorf("accepted %s", host)
		}
	}
	for _, host := range []string{"8.8.8.8", "2606:4700:4700::1111"} {
		if isDisallowedProbeIP(netip.MustParseAddr(host)) {
			t.Errorf("rejected %s", host)
		}
	}
}

func TestStaticProxyTargetCompatibility(t *testing.T) {
	inbound := model.NodeInbound{Protocol: kernel.ProtocolSOCKS}
	if err := ValidateTargetCompatibility(model.NodeKernel{KernelType: kernel.TypeXray, Version: "25.3.6"}, inbound); err == nil {
		t.Fatal("Xray SOCKS was accepted")
	}
	for _, version := range []string{"v1.10.9", "unknown"} {
		if err := ValidateTargetCompatibility(model.NodeKernel{KernelType: kernel.TypeSingbox, Version: version}, inbound); err == nil {
			t.Fatalf("accepted unsupported sing-box %s", version)
		}
	}
	if err := ValidateTargetCompatibility(model.NodeKernel{KernelType: kernel.TypeSingbox, Version: "v1.11.0"}, inbound); err != nil {
		t.Fatal(err)
	}
	if err := ValidateTargetCompatibility(model.NodeKernel{KernelType: kernel.TypeSingbox, Version: "latest", InstalledVersion: "sing-box version 1.13.4"}, inbound); err != nil {
		t.Fatal(err)
	}
}
