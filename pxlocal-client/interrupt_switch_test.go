package main

import (
	"bufio"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestDesktopSwitchInterruptsOldHTTPTunnels(t *testing.T) {
	listeners, err := reservePorts(0, 0, 0)
	if err != nil {
		t.Fatal(err)
	}
	cfg := defaults()
	cfg.Mode, cfg.HTTPPort, cfg.SOCKSPort = "direct", listenerPort(listeners[0]), listenerPort(listeners[1])
	cfg.Profiles = []Profile{{ID: "one", Host: "one.example.com", Port: 443}, {ID: "two", Host: "two.example.com", Port: 443}}
	_ = listeners[0].Close()
	_ = listeners[1].Close()
	target := listeners[2]
	defer target.Close()
	go func() {
		for {
			conn, err := target.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				_, _ = io.Copy(conn, conn)
			}()
		}
	}()
	a := &app{cfg: cfg, path: filepath.Join(t.TempDir(), "config.json")}
	if err := a.setRunning(true); err != nil {
		t.Fatal(err)
	}
	defer a.shutdown()

	tunnel := func() (net.Conn, *bufio.Reader) {
		t.Helper()
		conn, err := net.DialTimeout("tcp", localAddress(cfg.HTTPPort), time.Second)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
		_ = conn.SetDeadline(time.Now().Add(2 * time.Second))
		address := target.Addr().String()
		_, _ = fmt.Fprintf(conn, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", address, address)
		buffer := bufio.NewReader(conn)
		reply, err := http.ReadResponse(buffer, &http.Request{Method: http.MethodConnect})
		if err != nil || reply.StatusCode != http.StatusOK {
			t.Fatalf("CONNECT failed: %v %v", reply, err)
		}
		return conn, buffer
	}
	socksTunnel := func() (net.Conn, *bufio.Reader) {
		t.Helper()
		conn, err := net.DialTimeout("tcp", localAddress(cfg.SOCKSPort), time.Second)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
		_ = conn.SetDeadline(time.Now().Add(2 * time.Second))
		_, _ = conn.Write([]byte{5, 1, 0})
		buffer := bufio.NewReader(conn)
		greeting := make([]byte, 2)
		if _, err := io.ReadFull(buffer, greeting); err != nil || greeting[0] != 5 || greeting[1] != 0 {
			t.Fatalf("SOCKS greeting failed: %v %v", greeting, err)
		}
		port := listenerPort(target)
		_, _ = conn.Write([]byte{5, 1, 0, 1, 127, 0, 0, 1, byte(port >> 8), byte(port)})
		reply := make([]byte, 10)
		if _, err := io.ReadFull(buffer, reply); err != nil || reply[1] != 0 {
			t.Fatalf("SOCKS connect failed: %v %v", reply, err)
		}
		return conn, buffer
	}
	echo := func(conn net.Conn, buffer *bufio.Reader) {
		t.Helper()
		if _, err := conn.Write([]byte("ping")); err != nil {
			t.Fatal(err)
		}
		reply := make([]byte, 4)
		if _, err := io.ReadFull(buffer, reply); err != nil || string(reply) != "ping" {
			t.Fatalf("existing tunnel failed: %q %v", reply, err)
		}
	}
	conn, buffer := tunnel()
	if err := a.action("select", actionInput{ID: "two"}); err != nil {
		t.Fatal(err)
	}
	echo(conn, buffer)
	if err := a.action("interrupt-on-switch", actionInput{Enabled: true}); err != nil {
		t.Fatal(err)
	}
	if err := a.action("select", actionInput{ID: "two"}); err != nil {
		t.Fatal(err)
	}
	echo(conn, buffer)
	if err := a.action("select", actionInput{ID: "one"}); err != nil {
		t.Fatal(err)
	}
	if _, err := buffer.ReadByte(); err == nil {
		t.Fatal("old tunnel remained open after node change")
	} else if timeout, ok := err.(net.Error); ok && timeout.Timeout() {
		t.Fatalf("old tunnel was not closed promptly: %v", err)
	}
	newConn, newBuffer := tunnel()
	echo(newConn, newBuffer)
	socks, socksBuffer := socksTunnel()
	echo(socks, socksBuffer)
	if err := a.action("mode", actionInput{Mode: "rule"}); err != nil {
		t.Fatal(err)
	}
	for _, old := range []*bufio.Reader{newBuffer, socksBuffer} {
		if _, err := old.ReadByte(); err == nil {
			t.Fatal("tunnel remained open after mode change")
		} else if timeout, ok := err.(net.Error); ok && timeout.Timeout() {
			t.Fatalf("tunnel did not close on mode change: %v", err)
		}
	}
}

func TestClashSwitchInterruptIsNonFatal(t *testing.T) {
	var selected atomic.Bool
	var disconnects atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/proxies":
			current := "Old"
			if selected.Load() {
				current = "New"
			}
			_, _ = fmt.Fprintf(w, `{"proxies":{"Group":{"type":"Selector","now":%q,"all":["Old","New"]}}}`, current)
		case r.Method == http.MethodPut && r.URL.Path == "/proxies/Group":
			selected.Store(true)
			w.WriteHeader(http.StatusNoContent)
		case r.Method == http.MethodDelete && r.URL.Path == "/connections":
			disconnects.Add(1)
			w.WriteHeader(http.StatusServiceUnavailable)
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	cfg := defaults()
	cfg.Engine, cfg.InterruptOnSwitch = "mihomo", true
	run := &mihomoRuntime{controller: newMihomoController(strings.TrimPrefix(server.URL, "http://"), "")}
	a := &app{cfg: cfg, run: run, path: filepath.Join(t.TempDir(), "config.json")}
	for range 2 {
		if _, err := a.mihomoAction(t.Context(), "mihomo-select", actionInput{Group: "Group", Name: "New"}); err != nil {
			t.Fatal(err)
		}
	}
	saved, _ := a.routing()
	logs := a.logs.list()
	if disconnects.Load() != 1 || saved.XrayGroups["Group"] != "New" || len(logs) != 1 ||
		logs[0].Level != "WARN" || !strings.Contains(logs[0].Message, "断开旧连接失败") {
		t.Fatalf("switch and disconnect failure: calls=%d groups=%v logs=%v", disconnects.Load(), saved.XrayGroups, logs)
	}
}

func TestProxyTrackerClosesPreSwitchDials(t *testing.T) {
	run := &proxyRuntime{}
	before := run.connectionGeneration()
	run.closeAllConnections()
	client, peer := net.Pipe()
	defer peer.Close()
	if conn, err := run.trackConnection(client, before); err == nil || conn != nil {
		t.Fatal("dial started before interruption registered after the switch")
	}
	if _, err := peer.Read(make([]byte, 1)); err != io.EOF {
		t.Fatalf("stale socket remained open: %v", err)
	}
}
