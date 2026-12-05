package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"maps"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
)

const connectTimeout = 12 * time.Second

var errRuleRejected = errors.New("规则已拒绝连接")

type bufferedConn struct {
	net.Conn
	reader *bufio.Reader
}

func (c bufferedConn) Read(p []byte) (int, error) { return c.reader.Read(p) }

func (c bufferedConn) CloseWrite() error {
	return closeWrite(c.Conn)
}

func closeWrite(conn net.Conn) error {
	if w, ok := conn.(interface{ CloseWrite() error }); ok {
		return w.CloseWrite()
	}
	return conn.Close()
}

type proxyTraffic struct {
	up, down atomic.Int64
	rate     atomic.Pointer[trafficRate]
}

func (t *proxyTraffic) sample(ctx context.Context) {
	previousAt := time.Now()
	var previousUp, previousDown int64
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			now := time.Now()
			up, down := t.up.Load(), t.down.Load()
			seconds := now.Sub(previousAt).Seconds()
			t.rate.Store(&trafficRate{
				Up:   int64(float64(up-previousUp) / seconds),
				Down: int64(float64(down-previousDown) / seconds),
			})
			previousAt, previousUp, previousDown = now, up, down
		}
	}
}

// Count bytes on the destination side, after any upstream CONNECT handshake.
type trafficConn struct {
	net.Conn
	traffic *proxyTraffic
}

func (c trafficConn) Read(p []byte) (int, error) {
	n, err := c.Conn.Read(p)
	c.traffic.down.Add(int64(n))
	return n, err
}

func (c trafficConn) Write(p []byte) (int, error) {
	n, err := c.Conn.Write(p)
	c.traffic.up.Add(int64(n))
	return n, err
}

func (c trafficConn) CloseWrite() error {
	return closeWrite(c.Conn)
}

func openTLS(ctx context.Context, p Profile) (net.Conn, time.Duration, error) {
	address, name := p.Host, p.Host
	if p.IP != "" {
		address = p.IP
	}
	if p.SNI != "" {
		name = p.SNI
	}
	start := time.Now()
	dialer := tls.Dialer{NetDialer: &net.Dialer{Timeout: connectTimeout}, Config: &tls.Config{
		ServerName: name, MinVersion: tls.VersionTLS12, NextProtos: []string{"http/1.1"},
		InsecureSkipVerify: p.Insecure, // Explicit per-profile option for testing self-signed nodes.
	}}
	conn, err := dialer.DialContext(ctx, "tcp", net.JoinHostPort(address, strconv.Itoa(p.Port)))
	if err != nil {
		return nil, 0, errors.New("上游 TLS 握手失败，请检查地址、SNI 和证书")
	}
	return conn, time.Since(start), nil
}

func upstreamConnect(ctx context.Context, p Profile, target string) (net.Conn, time.Duration, error) {
	ctx, cancel := context.WithTimeout(ctx, connectTimeout)
	defer cancel()
	conn, latency, err := openTLS(ctx, p)
	if err != nil {
		return nil, 0, err
	}
	success := false
	defer func() {
		if !success {
			conn.Close()
		}
	}()
	deadline, _ := ctx.Deadline()
	if err := conn.SetDeadline(deadline); err != nil {
		return nil, latency, errors.New("无法设置上游连接超时")
	}
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	request := &http.Request{Method: http.MethodConnect, URL: &url.URL{Host: target}, Host: target, Header: make(http.Header)}
	if p.Username != "" {
		basic := base64.StdEncoding.EncodeToString([]byte(p.Username + ":" + p.Password))
		request.Header.Set("Proxy-Authorization", "Basic "+basic)
	}
	if err := request.Write(conn); err != nil {
		return nil, latency, errors.New("无法向上游发送 CONNECT")
	}
	limited := &io.LimitedReader{R: conn, N: 64 << 10}
	buffer := bufio.NewReader(limited)
	response, err := http.ReadResponse(buffer, request)
	if err != nil {
		return nil, latency, errors.New("上游 CONNECT 响应无效")
	}
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		return nil, latency, fmt.Errorf("上游拒绝 CONNECT（HTTP %d）", response.StatusCode)
	}
	// CONNECT switches protocols immediately after the response headers.
	// Keep any tunnel data the response parser read ahead.
	limited.N = (1 << 63) - 1
	if err := conn.SetDeadline(time.Time{}); err != nil {
		return nil, latency, errors.New("无法建立上游隧道")
	}
	if !stop() {
		return nil, latency, errors.New("上游连接超时")
	}
	success = true
	return bufferedConn{Conn: conn, reader: buffer}, latency, nil
}

func destination(address string, defaultPort int) (string, string, error) {
	host, port, err := net.SplitHostPort(address)
	if err != nil && defaultPort != 0 && validHost(canonicalHost(address)) {
		host, port, err = address, strconv.Itoa(defaultPort), nil
	}
	portNumber, portErr := strconv.Atoi(port)
	host = canonicalHost(host)
	if err != nil || portErr != nil || !validPort(portNumber) || !validHost(host) {
		return "", "", errors.New("目的地址无效")
	}
	return host, strconv.Itoa(portNumber), nil
}

func (a *app) dial(ctx context.Context, address string, traffic *proxyTraffic) (net.Conn, error) {
	host, port, err := destination(address, 0)
	if err != nil {
		return nil, err
	}
	cfg, activeRules := a.routing()
	addresses := []netip.Addr{}
	if ip, err := netip.ParseAddr(host); err == nil {
		addresses = append(addresses, ip)
	} else if cfg.Mode != "direct" {
		lookupCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
		addresses, _ = net.DefaultResolver.LookupNetIP(lookupCtx, "ip", host)
		cancel()
	}
	decision := activeRules.decision(cfg.Mode, host, addresses)
	target := net.JoinHostPort(host, port)
	if decision.Action == "reject" {
		a.logs.addEntry(logEntry{At: time.Now(), Level: "WARN", Target: host, Message: "规则已拒绝连接",
			route: localSiteRoute(decision, "", "")})
		return nil, errRuleRejected
	}
	if decision.Action == "proxy" {
		p, ok := cfg.profile(cfg.Active)
		if !ok {
			a.logs.add("ERROR", host, "请选择上游节点")
			return nil, errors.New("请选择上游节点")
		}
		conn, latency, err := upstreamConnect(ctx, p, target)
		a.recordProbe(p, latency, err)
		if err != nil {
			a.logs.add("ERROR", host, err.Error())
			return nil, err
		}
		a.logs.addEntry(logEntry{At: time.Now(), Level: "PROXY", Target: host, Message: "已通过上游连接",
			route: localSiteRoute(decision, p.Name, siteSource(cfg, p.Feed))})
		return trafficConn{conn, traffic}, nil
	}
	if decision.Private.IsValid() {
		target = net.JoinHostPort(decision.Private.String(), port)
	}
	dialer := net.Dialer{Timeout: connectTimeout}
	// Check the actual resolved address, including direct mode where DNS
	// resolution is delegated to the dialer.
	dialer.Control = func(_, address string, _ syscall.RawConn) error {
		host, port, _ := net.SplitHostPort(address)
		ip, _ := netip.ParseAddr(host)
		n, _ := strconv.Atoi(port)
		if (ip.Unmap().IsLoopback() || ip.IsUnspecified()) && (n == cfg.HTTPPort || n == cfg.SOCKSPort || n == a.controlPort) {
			return errors.New("拒绝回连本地代理监听端口")
		}
		return nil
	}
	conn, err := dialer.DialContext(ctx, "tcp", target)
	if err != nil {
		a.logs.add("ERROR", host, "直连失败")
		return nil, errors.New("直连失败")
	}
	a.logs.addEntry(logEntry{At: time.Now(), Level: "DIRECT", Target: host, Message: "已直连",
		route: localSiteRoute(decision, "", "")})
	return trafficConn{conn, traffic}, nil
}

func bridge(ctx context.Context, left, right net.Conn) {
	defer left.Close()
	defer right.Close()
	stop := context.AfterFunc(ctx, func() {
		left.Close()
		right.Close()
	})
	defer stop()
	done := make(chan struct{})
	pump := func(dst, src net.Conn) {
		if _, err := io.Copy(dst, src); err == nil {
			if dst, ok := dst.(interface{ CloseWrite() error }); ok {
				_ = dst.CloseWrite()
				return
			}
		}
		dst.Close()
		src.Close()
	}
	go func() {
		defer close(done)
		pump(right, left)
	}()
	pump(left, right)
	<-done
}

func (a *app) httpProxy(runtime context.Context, traffic *proxyTraffic) http.Handler {
	transport := &http.Transport{
		DialContext:       func(ctx context.Context, _, address string) (net.Conn, error) { return a.dial(ctx, address, traffic) },
		DisableKeepAlives: true, DisableCompression: true, ResponseHeaderTimeout: 30 * time.Second,
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodConnect {
			host, port, err := destination(r.Host, 443)
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			upstream, err := a.dial(r.Context(), net.JoinHostPort(host, port), traffic)
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadGateway)
				return
			}
			local, rw, err := http.NewResponseController(w).Hijack()
			if err != nil {
				upstream.Close()
				return
			}
			_ = local.SetDeadline(time.Time{})
			if _, err = rw.WriteString("HTTP/1.1 200 Connection Established\r\n\r\n"); err == nil {
				err = rw.Flush()
			}
			if err != nil {
				local.Close()
				upstream.Close()
				return
			}
			bridge(runtime, bufferedConn{local, rw.Reader}, upstream)
			return
		}

		if !r.URL.IsAbs() || r.URL.Scheme != "http" || r.URL.User != nil {
			http.Error(w, "此端口仅接受 HTTP 代理请求", http.StatusBadRequest)
			return
		}
		request := r.Clone(r.Context())
		request.RequestURI = ""
		request.Host = r.URL.Host
		removeHopHeaders(request.Header)
		response, err := transport.RoundTrip(request)
		if err != nil {
			http.Error(w, "代理请求失败", http.StatusBadGateway)
			return
		}
		defer response.Body.Close()
		removeHopHeaders(response.Header)
		maps.Copy(w.Header(), response.Header)
		w.WriteHeader(response.StatusCode)
		_, _ = io.Copy(w, response.Body)
	})
}

func removeHopHeaders(headers http.Header) {
	for _, line := range headers.Values("Connection") {
		for _, key := range strings.Split(line, ",") {
			headers.Del(strings.TrimSpace(key))
		}
	}
	for _, key := range []string{"Connection", "Proxy-Connection", "Proxy-Authenticate", "Proxy-Authorization", "Keep-Alive", "TE", "Trailer", "Transfer-Encoding", "Upgrade"} {
		headers.Del(key)
	}
}

func (a *app) socksProxy(ctx context.Context, conn net.Conn, traffic *proxyTraffic) {
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	_ = conn.SetDeadline(time.Now().Add(connectTimeout))
	read := bufio.NewReader(conn)
	version, err := read.ReadByte()
	if err != nil || version != 5 {
		return
	}
	count, err := read.ReadByte()
	if err != nil {
		return
	}
	methods := make([]byte, count)
	if _, err := io.ReadFull(read, methods); err != nil {
		return
	}
	if !strings.ContainsRune(string(methods), 0) {
		_, _ = conn.Write([]byte{5, 255})
		return
	}
	if _, err := conn.Write([]byte{5, 0}); err != nil {
		return
	}
	reply := func(status byte) error {
		_, err := conn.Write([]byte{5, status, 0, 1, 0, 0, 0, 0, 0, 0})
		return err
	}
	var header [4]byte
	if _, err := io.ReadFull(read, header[:]); err != nil || header[0] != 5 || header[2] != 0 {
		return
	}
	if header[1] != 1 {
		_ = reply(7)
		return
	}
	var size byte
	switch header[3] {
	case 1:
		size = 4
	case 4:
		size = 16
	case 3:
		size, err = read.ReadByte()
		if err != nil || size == 0 {
			return
		}
	default:
		_ = reply(8)
		return
	}
	address := make([]byte, int(size)+2)
	if _, err := io.ReadFull(read, address); err != nil {
		return
	}
	host := string(address[:size])
	if header[3] != 3 {
		host = net.IP(address[:size]).String()
	}
	port := binary.BigEndian.Uint16(address[size:])
	upstream, err := a.dial(ctx, net.JoinHostPort(host, strconv.Itoa(int(port))), traffic)
	if err != nil {
		if errors.Is(err, errRuleRejected) {
			_ = reply(2)
		} else {
			_ = reply(4)
		}
		return
	}
	defer upstream.Close()
	if reply(0) != nil {
		return
	}
	_ = conn.SetDeadline(time.Time{})
	bridge(ctx, bufferedConn{conn, read}, upstream)
}
