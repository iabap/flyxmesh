package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestHTTPSConnect(t *testing.T) {
	sni := make(chan string, 2)
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodConnect || r.Host != "example.com:443" {
			http.Error(w, "unexpected request", http.StatusBadRequest)
			return
		}
		r.Header.Set("Authorization", r.Header.Get("Proxy-Authorization"))
		if u, pass, ok := r.BasicAuth(); !ok || u != "example-user" || pass != "secret-password" {
			w.Header().Set("Proxy-Authenticate", `Basic realm="sensitive-realm"`)
			http.Error(w, "sensitive-body", http.StatusProxyAuthRequired)
			return
		}
		c, rw, err := http.NewResponseController(w).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer c.Close()
		_ = c.SetDeadline(time.Now().Add(3 * time.Second))
		_, _ = rw.WriteString("HTTP/1.1 200 Connection Established\r\n\r\nready")
		_ = rw.Flush()
		_, _ = io.CopyN(c, rw, 4)
	}))
	server.TLS = &tls.Config{GetConfigForClient: func(hello *tls.ClientHelloInfo) (*tls.Config, error) {
		select {
		case sni <- hello.ServerName:
		default:
		}
		return nil, nil
	}}
	server.StartTLS()
	defer server.Close()
	ip, portString, _ := net.SplitHostPort(server.Listener.Addr().String())
	port, _ := strconv.Atoi(portString)
	p := Profile{Host: "unresolved.example.test", Port: port, IP: ip, SNI: "tls.example.com",
		Username: "example-user", Password: "secret-password"}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if c, _, err := upstreamConnect(ctx, p, "example.com:443"); err == nil {
		c.Close()
		t.Fatal("default TLS accepted a test certificate")
	}
	p.Insecure = true
	conn, latency, err := upstreamConnect(ctx, p, "example.com:443")
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(3 * time.Second))
	if latency <= 0 || <-sni != p.SNI || <-sni != p.SNI {
		t.Fatal("TLS handshake did not use configured SNI")
	}
	response := make([]byte, 5)
	if _, err := io.ReadFull(conn, response); err != nil || string(response) != "ready" {
		t.Fatalf("lost buffered tunnel data: %q %v", response, err)
	}
	if _, err := io.WriteString(conn, "ping"); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadFull(conn, response[:4]); err != nil || string(response[:4]) != "ping" {
		t.Fatalf("bad echo: %q %v", response[:4], err)
	}
	p.Password = "wrong"
	if _, _, err := upstreamConnect(ctx, p, "example.com:443"); err == nil || err.Error() != "上游拒绝 CONNECT（HTTP 407）" {
		t.Fatalf("wanted a redacted authentication error, got %v", err)
	}
}

func TestLocalHTTPAndSOCKSUsePrivateDirectRoute(t *testing.T) {
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Proxy-Authorization") != "" {
			t.Error("proxy authorization forwarded to origin")
		}
		_, _ = io.WriteString(w, "origin")
	}))
	defer target.Close()
	cfg := defaults()
	cfg.Mode = "global" // Private destination must stay direct even without an upstream.
	a := &app{cfg: cfg}
	var traffic proxyTraffic
	checkTraffic := func(protocol string, transfer func()) {
		t.Helper()
		up, down := traffic.up.Load(), traffic.down.Load()
		transfer()
		if traffic.up.Load() <= up || traffic.down.Load() <= down {
			t.Fatalf("%s transfer did not count bytes in both directions", protocol)
		}
	}
	proxy := httptest.NewServer(a.httpProxy(context.Background(), &traffic))
	defer proxy.Close()
	client := http.Client{Timeout: 4 * time.Second, Transport: &http.Transport{Proxy: func(*http.Request) (*url.URL, error) { return url.Parse(proxy.URL) }}}
	req, _ := http.NewRequest("GET", target.URL, nil)
	req.Header.Set("Proxy-Authorization", "Basic synthetic")
	checkTraffic("HTTP", func() {
		resp, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		data, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if resp.StatusCode != 200 || string(data) != "origin" {
			t.Fatalf("plain proxy request: %d %q", resp.StatusCode, data)
		}
	})
	host, portText, _ := net.SplitHostPort(target.Listener.Addr().String())
	proxyHost := strings.TrimPrefix(proxy.URL, "http://")
	tunnel, err := net.DialTimeout("tcp", proxyHost, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer tunnel.Close()
	_ = tunnel.SetDeadline(time.Now().Add(3 * time.Second))
	_, _ = fmt.Fprintf(tunnel, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", target.Listener.Addr(), target.Listener.Addr())
	reader := bufio.NewReader(tunnel)
	handshake, err := http.ReadResponse(reader, &http.Request{Method: http.MethodConnect})
	if err != nil || handshake.StatusCode != 200 {
		t.Fatalf("local CONNECT failed: %v %v", handshake, err)
	}
	checkTraffic("HTTP CONNECT", func() { requestOrigin(t, tunnel, reader) })

	port, _ := strconv.Atoi(portText)
	peer, clientConn := net.Pipe()
	defer clientConn.Close()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go a.socksProxy(ctx, peer, &traffic)
	_ = clientConn.SetDeadline(time.Now().Add(3 * time.Second))
	_, _ = clientConn.Write([]byte{5, 1, 0})
	reply := make([]byte, 10)
	if _, err := io.ReadFull(clientConn, reply[:2]); err != nil || reply[0] != 5 || reply[1] != 0 {
		t.Fatalf("bad greeting: %v %v", reply[:2], err)
	}
	wire := append([]byte{5, 1, 0, 1}, net.ParseIP(host).To4()...)
	wire = append(wire, byte(port>>8), byte(port))
	_, _ = clientConn.Write(wire)
	if _, err := io.ReadFull(clientConn, reply); err != nil || reply[1] != 0 {
		t.Fatalf("bad SOCKS5 connection: %v %v", reply, err)
	}
	checkTraffic("SOCKS5", func() { requestOrigin(t, clientConn, bufio.NewReader(clientConn)) })
}

func requestOrigin(t *testing.T, conn net.Conn, reader *bufio.Reader) {
	t.Helper()
	_, _ = io.WriteString(conn, "GET / HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
	resp, err := http.ReadResponse(reader, &http.Request{Method: http.MethodGet})
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil || resp.StatusCode != 200 || string(data) != "origin" {
		t.Fatalf("tunnel returned %d %q %v", resp.StatusCode, data, err)
	}
}
