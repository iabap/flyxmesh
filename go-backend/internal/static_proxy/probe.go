package static_proxy

import (
	"bufio"
	"context"
	"crypto/tls"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"go-backend/internal/store/model"
)

const (
	defaultProbeTimeout    = 10 * time.Second
	defaultProbeConcurrent = 8
	maxEchoBodyBytes       = 64 * 1024
)

// DefaultEchoEndpoints are HTTPS IP echo endpoints queried through the proxy
// during pool/binding probes. Overridable in tests.
var DefaultEchoEndpoints = []string{
	"https://api.ipify.org?format=json",
	"https://ifconfig.me/ip",
	"https://1.1.1.1/cdn-cgi/trace",
}

// AllowPrivateProbeTargetsForTesting disables SSRF private-IP filtering for
// local unit/contract tests running against loopback mock proxies.
var AllowPrivateProbeTargetsForTesting = false

// ProbeTarget describes an upstream static proxy with decrypted password.
type ProbeTarget struct {
	ID       int64
	Protocol string
	Host     string
	Port     int
	Username string
	Password string
	Revision int64
}

// ProbeResult captures the outcome of probing one upstream static proxy.
type ProbeResult struct {
	ProxyID   int64  `json:"proxyId"`
	Revision  int64  `json:"revision"`
	OK        bool   `json:"ok"`
	Status    string `json:"status"`
	ExitIP    string `json:"exitIp,omitempty"`
	LatencyMs int64  `json:"latencyMs,omitempty"`
	ErrorCode string `json:"errorCode,omitempty"`
	Error     string `json:"error,omitempty"`
	CheckedAt int64  `json:"checkedAt"`
}

// ProbeProxy connects to the upstream SOCKS5/HTTP proxy, authenticates, sends
// an HTTPS request to the echo endpoint without redirects, and extracts ExitIP.
func ProbeProxy(ctx context.Context, target ProbeTarget, echoURLs []string) ProbeResult {
	if len(echoURLs) == 0 {
		echoURLs = DefaultEchoEndpoints
	}
	res := ProbeResult{
		ProxyID:   target.ID,
		Revision:  target.Revision,
		Status:    model.StaticProxyStatusOffline,
		CheckedAt: time.Now().UnixMilli(),
	}

	probeCtx, cancel := context.WithTimeout(ctx, defaultProbeTimeout)
	defer cancel()

	dialTarget, errCode, err := ResolvePublicProbeAddress(probeCtx, target.Host, target.Port)
	if err != nil {
		res.ErrorCode = errCode
		res.Error = err.Error()
		return res
	}

	var lastErrCode, lastErr string
	for _, rawEcho := range echoURLs {
		start := time.Now()
		exitIP, code, err := probeViaEchoURL(probeCtx, dialTarget, target, rawEcho)
		if err == nil {
			lat := time.Since(start).Milliseconds()
			if lat < 1 {
				lat = 1
			}
			res.OK = true
			res.Status = model.StaticProxyStatusOnline
			res.ExitIP = exitIP
			res.LatencyMs = lat
			res.ErrorCode = "ok"
			return res
		}
		lastErrCode = code
		lastErr = safeProbeError(code)
		// Auth or connection errors won't improve by trying another echo URL.
		if code == "auth_failed" || code == "ssrf_blocked" || code == "panel_no_route" || code == "proxy_connect_failed" {
			break
		}
	}

	res.ErrorCode = lastErrCode
	res.Error = lastErr

	return res
}

// ProbeBatch probes targets concurrently with bounded parallelism.
func ProbeBatch(ctx context.Context, targets []ProbeTarget, echoURLs []string) []ProbeResult {
	startedAt := time.Now().UnixMilli()
	results := make([]ProbeResult, len(targets))
	if len(targets) == 0 {
		return results
	}
	workers := defaultProbeConcurrent
	if len(targets) < workers {
		workers = len(targets)
	}
	sem := make(chan struct{}, workers)
	var wg sync.WaitGroup
	for i, t := range targets {
		wg.Add(1)
		go func(idx int, tgt ProbeTarget) {
			defer wg.Done()
			select {
			case sem <- struct{}{}:
				defer func() { <-sem }()
			case <-ctx.Done():
				results[idx] = ProbeResult{
					ProxyID:   tgt.ID,
					Revision:  tgt.Revision,
					Status:    model.StaticProxyStatusOffline,
					ErrorCode: "cancelled",
					Error:     "探测已取消",
				}
				return
			}
			results[idx] = ProbeProxy(ctx, tgt, echoURLs)
			results[idx].CheckedAt = startedAt
		}(i, t)
	}
	wg.Wait()
	return results
}

func ResolvePublicProbeAddress(ctx context.Context, host string, port int) (string, string, error) {
	cleanHost := strings.Trim(strings.TrimSpace(host), "[]")
	if cleanHost == "" || port < 1 || port > 65535 {
		return "", "invalid_target", errors.New("代理地址或端口无效")
	}
	if ip, err := netip.ParseAddr(cleanHost); err == nil {
		if !AllowPrivateProbeTargetsForTesting && isDisallowedProbeIP(ip) {
			return "", "ssrf_blocked", errors.New("禁止探测内网或保留地址")
		}
		return net.JoinHostPort(ip.String(), strconv.Itoa(port)), "", nil
	}

	ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", cleanHost)
	if err != nil || len(ips) == 0 {
		return "", "dns_failed", errors.New("代理域名解析失败")
	}
	for _, candidate := range ips {
		if !AllowPrivateProbeTargetsForTesting && isDisallowedProbeIP(candidate.Unmap()) {
			return "", "ssrf_blocked", errors.New("代理域名解析到内网或保留地址")
		}
	}
	return net.JoinHostPort(ips[0].Unmap().String(), strconv.Itoa(port)), "", nil
}

var blockedProbeNetworks = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"),
	netip.MustParsePrefix("100.64.0.0/10"),
	netip.MustParsePrefix("192.0.0.0/24"),
	netip.MustParsePrefix("192.0.2.0/24"),
	netip.MustParsePrefix("192.88.99.0/24"),
	netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("198.51.100.0/24"),
	netip.MustParsePrefix("203.0.113.0/24"),
	netip.MustParsePrefix("240.0.0.0/4"),
	netip.MustParsePrefix("2001::/23"),
	netip.MustParsePrefix("2001:db8::/32"),
	netip.MustParsePrefix("2002::/16"),
	netip.MustParsePrefix("3fff::/20"),
}
var publicIPv6 = netip.MustParsePrefix("2000::/3")

func isDisallowedProbeIP(ip netip.Addr) bool {
	if !ip.IsGlobalUnicast() || ip.IsPrivate() || ip.Is4In6() || ip.Zone() != "" ||
		(ip.Is6() && !publicIPv6.Contains(ip)) {
		return true
	}
	for _, network := range blockedProbeNetworks {
		if network.Contains(ip) {
			return true
		}
	}
	return false
}

func safeProbeError(code string) string {
	switch code {
	case "auth_failed":
		return "代理认证失败"
	case "panel_no_route":
		return "面板服务器没有到代理的网络"
	case "proxy_connect_failed":
		return "无法连接代理"
	case "timeout":
		return "连接超时"
	default:
		return "无法通过代理获取出口 IP"
	}
}

func probeViaEchoURL(ctx context.Context, dialTarget string, target ProbeTarget, rawEcho string) (string, string, error) {
	u, err := url.Parse(rawEcho)
	if err != nil {
		return "", "invalid_echo_url", err
	}
	echoHost := u.Hostname()
	echoPort := u.Port()
	if echoPort == "" {
		if strings.EqualFold(u.Scheme, "https") {
			echoPort = "443"
		} else {
			echoPort = "80"
		}
	}
	portNum, err := strconv.Atoi(echoPort)
	if err != nil || portNum < 1 || portNum > 65535 {
		return "", "invalid_echo_url", errors.New("回显端口无效")
	}

	tunnelConn, code, err := dialThroughProxy(ctx, dialTarget, target, echoHost, portNum)
	if err != nil {
		return "", code, err
	}
	defer tunnelConn.Close()

	if deadline, ok := ctx.Deadline(); ok {
		_ = tunnelConn.SetDeadline(deadline)
	}

	var ioConn net.Conn = tunnelConn
	if strings.EqualFold(u.Scheme, "https") {
		tlsCfg := &tls.Config{
			ServerName: echoHost,
			MinVersion: tls.VersionTLS12,
		}
		if AllowPrivateProbeTargetsForTesting && u.Hostname() == "127.0.0.1" {
			tlsCfg.InsecureSkipVerify = true
		}
		tlsConn := tls.Client(tunnelConn, tlsCfg)
		if err := tlsConn.HandshakeContext(ctx); err != nil {
			return "", "tls_handshake_failed", fmt.Errorf("TLS 握手失败: %v", err)
		}
		ioConn = tlsConn
	}

	reqPath := u.RequestURI()
	if reqPath == "" {
		reqPath = "/"
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawEcho, nil)
	if err != nil {
		return "", "request_build_failed", err
	}
	req.Host = u.Host
	req.Header.Set("User-Agent", "flyx-static-proxy-probe/1.0")
	req.Header.Set("Accept", "application/json, text/plain, */*")
	req.Header.Set("Connection", "close")
	if err := req.Write(ioConn); err != nil {
		return "", "echo_write_failed", fmt.Errorf("请求回显端点失败: %v", err)
	}

	reader := bufio.NewReader(io.LimitReader(ioConn, maxEchoBodyBytes+16*1024))
	resp, err := http.ReadResponse(reader, req)
	if err != nil {
		return "", "echo_read_failed", fmt.Errorf("读取回显响应失败: %v", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode >= 300 && resp.StatusCode < 400 {
		return "", "redirect_disallowed", fmt.Errorf("回显端点返回重定向 %d", resp.StatusCode)
	}
	if resp.StatusCode != http.StatusOK {
		return "", "echo_http_error", fmt.Errorf("回显端点返回状态码 %d", resp.StatusCode)
	}
	bodyBytes, err := io.ReadAll(io.LimitReader(resp.Body, maxEchoBodyBytes))
	if err != nil {
		return "", "echo_read_failed", fmt.Errorf("读取响应体失败: %v", err)
	}
	exitIP := parseEchoExitIP(bodyBytes)
	if exitIP == "" {
		return "", "echo_parse_failed", errors.New("无法从回显响应解析出口 IP")
	}
	return exitIP, "ok", nil
}

func dialThroughProxy(ctx context.Context, dialTarget string, target ProbeTarget, destHost string, destPort int) (net.Conn, string, error) {
	dialer := &net.Dialer{Timeout: defaultProbeTimeout}
	conn, err := dialer.DialContext(ctx, "tcp", dialTarget)
	if err != nil {
		if isNoRouteError(err) {
			return nil, "panel_no_route", errors.New("面板服务器无到达代理地址的网络路由")
		}
		if errors.Is(err, context.DeadlineExceeded) {
			return nil, "timeout", errors.New("连接上游代理超时")
		}
		return nil, "proxy_connect_failed", fmt.Errorf("连接上游代理失败: %v", err)
	}
	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	}

	switch target.Protocol {
	case model.StaticProxyProtocolHTTP:
		if err := handshakeHTTPConnect(conn, destHost, destPort, target.Username, target.Password); err != nil {
			_ = conn.Close()
			if strings.Contains(err.Error(), "407") {
				return nil, "auth_failed", errors.New("上游 HTTP 代理认证失败 (407)")
			}
			return nil, "handshake_failed", err
		}
		return conn, "ok", nil
	case model.StaticProxyProtocolSOCKS5:
		code, err := handshakeSOCKS5(conn, destHost, destPort, target.Username, target.Password)
		if err != nil {
			_ = conn.Close()
			return nil, code, err
		}
		return conn, "ok", nil
	default:
		_ = conn.Close()
		return nil, "unsupported_protocol", fmt.Errorf("不支持的代理协议: %s", target.Protocol)
	}
}

func handshakeHTTPConnect(conn net.Conn, destHost string, destPort int, user, pass string) error {
	authority := net.JoinHostPort(destHost, strconv.Itoa(destPort))
	var b strings.Builder
	fmt.Fprintf(&b, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n", authority, authority)
	if user != "" || pass != "" {
		cred := base64.StdEncoding.EncodeToString([]byte(user + ":" + pass))
		fmt.Fprintf(&b, "Proxy-Authorization: Basic %s\r\n", cred)
	}
	b.WriteString("Proxy-Connection: keep-alive\r\n\r\n")
	if _, err := conn.Write([]byte(b.String())); err != nil {
		return fmt.Errorf("发送 HTTP CONNECT 失败: %v", err)
	}

	br := bufio.NewReader(io.LimitReader(conn, 16*1024))
	req := &http.Request{Method: http.MethodConnect}
	resp, err := http.ReadResponse(br, req)
	if err != nil {
		return fmt.Errorf("读取 HTTP CONNECT 响应失败: %v", err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("HTTP CONNECT 返回状态码 %d", resp.StatusCode)
	}
	return nil
}

func handshakeSOCKS5(conn net.Conn, destHost string, destPort int, user, pass string) (string, error) {
	hasAuth := user != "" || pass != ""
	methods := []byte{0x00}
	if hasAuth {
		methods = []byte{0x02, 0x00}
	}
	greeting := append([]byte{0x05, byte(len(methods))}, methods...)
	if _, err := conn.Write(greeting); err != nil {
		return "handshake_failed", fmt.Errorf("发送 SOCKS5 握手失败: %v", err)
	}

	methodReply := make([]byte, 2)
	if _, err := io.ReadFull(conn, methodReply); err != nil {
		return "handshake_failed", fmt.Errorf("读取 SOCKS5 握手响应失败: %v", err)
	}
	if methodReply[0] != 0x05 {
		return "handshake_failed", errors.New("非 SOCKS5 服务端响应")
	}
	switch methodReply[1] {
	case 0x00:
		// No authentication required.
	case 0x02:
		if !hasAuth {
			return "auth_failed", errors.New("上游 SOCKS5 需要账号密码认证")
		}
		if len(user) > 255 || len(pass) > 255 {
			return "auth_failed", errors.New("SOCKS5 账号或密码超过 255 字节")
		}
		authReq := make([]byte, 0, 3+len(user)+len(pass))
		authReq = append(authReq, 0x01, byte(len(user)))
		authReq = append(authReq, []byte(user)...)
		authReq = append(authReq, byte(len(pass)))
		authReq = append(authReq, []byte(pass)...)
		if _, err := conn.Write(authReq); err != nil {
			return "auth_failed", fmt.Errorf("发送 SOCKS5 认证失败: %v", err)
		}
		authResp := make([]byte, 2)
		if _, err := io.ReadFull(conn, authResp); err != nil {
			return "auth_failed", fmt.Errorf("读取 SOCKS5 认证响应失败: %v", err)
		}
		if authResp[1] != 0x00 {
			return "auth_failed", errors.New("上游 SOCKS5 账号或密码错误")
		}
	case 0xff:
		return "auth_failed", errors.New("上游 SOCKS5 拒绝所有认证方式")
	default:
		return "handshake_failed", fmt.Errorf("不支持的 SOCKS5 认证方式 0x%02x", methodReply[1])
	}

	if len(destHost) == 0 || len(destHost) > 255 {
		return "handshake_failed", errors.New("目标域名长度无效")
	}
	connectReq := make([]byte, 0, 7+len(destHost))
	connectReq = append(connectReq, 0x05, 0x01, 0x00, 0x03, byte(len(destHost)))
	connectReq = append(connectReq, []byte(destHost)...)
	connectReq = append(connectReq, byte(destPort>>8), byte(destPort&0xff))
	if _, err := conn.Write(connectReq); err != nil {
		return "handshake_failed", fmt.Errorf("发送 SOCKS5 CONNECT 失败: %v", err)
	}

	hdr := make([]byte, 4)
	if _, err := io.ReadFull(conn, hdr); err != nil {
		return "handshake_failed", fmt.Errorf("读取 SOCKS5 CONNECT 响应失败: %v", err)
	}
	if hdr[0] != 0x05 {
		return "handshake_failed", errors.New("SOCKS5 CONNECT 响应版本无效")
	}
	if hdr[1] != 0x00 {
		return "connect_rejected", fmt.Errorf("上游 SOCKS5 拒绝连接 (rep=0x%02x)", hdr[1])
	}
	switch hdr[3] {
	case 0x01:
		if _, err := io.ReadFull(conn, make([]byte, 4+2)); err != nil {
			return "handshake_failed", err
		}
	case 0x04:
		if _, err := io.ReadFull(conn, make([]byte, 16+2)); err != nil {
			return "handshake_failed", err
		}
	case 0x03:
		lenBuf := make([]byte, 1)
		if _, err := io.ReadFull(conn, lenBuf); err != nil {
			return "handshake_failed", err
		}
		if _, err := io.ReadFull(conn, make([]byte, int(lenBuf[0])+2)); err != nil {
			return "handshake_failed", err
		}
	default:
		return "handshake_failed", errors.New("SOCKS5 响应地址类型无效")
	}
	return "ok", nil
}

func parseEchoExitIP(body []byte) string {
	trimmed := strings.TrimSpace(string(body))
	if trimmed == "" {
		return ""
	}
	var payload struct {
		IP     string `json:"ip"`
		Origin string `json:"origin"`
	}
	if strings.HasPrefix(trimmed, "{") && json.Unmarshal(body, &payload) == nil {
		cand := strings.TrimSpace(payload.IP)
		if cand == "" {
			cand = strings.TrimSpace(strings.Split(payload.Origin, ",")[0])
		}
		if ip := net.ParseIP(cand); ip != nil {
			return ip.String()
		}
	}
	// Cloudflare trace format: "ip=1.2.3.4"
	for _, line := range strings.Split(trimmed, "\n") {
		line = strings.TrimSpace(line)
		if rest, ok := strings.CutPrefix(line, "ip="); ok {
			if ip := net.ParseIP(strings.TrimSpace(rest)); ip != nil {
				return ip.String()
			}
		}
	}
	if ip := net.ParseIP(trimmed); ip != nil {
		return ip.String()
	}
	return ""
}

func isNoRouteError(err error) bool {
	return errors.Is(err, syscall.ENETUNREACH) ||
		errors.Is(err, syscall.EADDRNOTAVAIL) ||
		errors.Is(err, syscall.EAFNOSUPPORT)
}
