package main

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"net/url"
	"sort"
	"strconv"
	"strings"
)

type xrayNode struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Protocol string `json:"protocol"`
	Feed     string `json:"feed"`
	outbound map[string]any
}

func decodeShareBase64(value string) ([]byte, error) {
	value = strings.Join(strings.Fields(value), "")
	for _, codec := range []*base64.Encoding{base64.RawStdEncoding, base64.StdEncoding, base64.RawURLEncoding, base64.URLEncoding} {
		if decoded, err := codec.DecodeString(value); err == nil {
			return decoded, nil
		}
	}
	return nil, errors.New("分享链接 Base64 无效")
}

var (
	noXrayNodes          = errors.New("未找到 Xray 兼容节点（VLESS、VMess、Trojan、SS、HTTP(S)、SOCKS5）")
	xrayRequiresSecurity = errors.New("当前 Xray 版本要求公网 VLESS 或 Trojan 节点使用 TLS、REALITY 或 VLESS 加密")
)

func parseXraySubscription(body []byte, feed string) ([]xrayNode, error) {
	if len(body) > maxYAML {
		return nil, errors.New("Xray 订阅文件过大")
	}
	text := strings.TrimSpace(string(stripBOM(body)))
	if !strings.Contains(text, "://") {
		decoded, err := decodeShareBase64(text)
		if err != nil {
			return nil, noXrayNodes
		}
		text = string(stripBOM(decoded))
	}
	var nodes []xrayNode
	var rejectedSecurity bool
	seen := make(map[string]bool)
	for _, line := range strings.Split(text, "\n") {
		raw := strings.TrimSpace(line)
		node, err := parseXrayURI(raw)
		if err != nil {
			rejectedSecurity = rejectedSecurity || errors.Is(err, xrayRequiresSecurity)
			continue
		}
		node.ID, node.Feed = feedID(feed+":", raw), feed
		if !seen[node.ID] {
			nodes = append(nodes, node)
			seen[node.ID] = true
		}
	}
	if len(nodes) == 0 {
		if rejectedSecurity {
			return nil, xrayRequiresSecurity
		}
		return nil, noXrayNodes
	}
	return nodes, nil
}

func parseXrayURI(raw string) (xrayNode, error) {
	protocol, rest, ok := strings.Cut(raw, "://")
	if !ok {
		return xrayNode{}, noXrayNodes
	}
	protocol = strings.ToLower(protocol)
	options := make(url.Values)
	var host, port, name, user, password string
	tlsDefault := false
	if protocol == "vmess" && !strings.Contains(rest, "@") {
		body, err := decodeShareBase64(rest)
		if err != nil {
			return xrayNode{}, err
		}
		var v map[string]any
		if json.Unmarshal(body, &v) != nil {
			return xrayNode{}, noXrayNodes
		}
		host, name, user = stringField(v, "add"), stringField(v, "ps"), stringField(v, "id")
		port = shareNumber(v["port"])
		for key, value := range map[string]string{
			"type": "net", "security": "tls", "sni": "sni", "fp": "fp", "alpn": "alpn", "path": "path",
			"host": "host", "serviceName": "path", "headerType": "type", "aid": "aid", "scy": "scy",
			"pcs": "pcs", "vcn": "vcn",
		} {
			options.Set(key, shareNumber(v[value]))
		}
	} else {
		// Legacy Shadowsocks links encode method:password@host:port together.
		if protocol == "ss" && !strings.Contains(strings.SplitN(rest, "#", 2)[0], "@") {
			encoded, fragment, _ := strings.Cut(rest, "#")
			if decoded, err := decodeShareBase64(encoded); err == nil {
				if index := strings.LastIndexByte(string(decoded), '@'); index > 0 {
					credentials, addr := string(decoded[:index]), string(decoded[index+1:])
					raw = "ss://" + base64.RawURLEncoding.EncodeToString([]byte(credentials)) + "@" + addr + "#" + fragment
				}
			}
		}
		u, err := url.Parse(raw)
		if err != nil {
			return xrayNode{}, noXrayNodes
		}
		host, port, name, options = u.Hostname(), u.Port(), u.Fragment, u.Query()
		if u.User != nil {
			user = u.User.Username()
			password, _ = u.User.Password()
		}
	}
	host = canonicalHost(host)
	if port == "" {
		switch protocol {
		case "http":
			port = "80"
		case "https":
			port = "443"
		case "socks", "socks5":
			port = "1080"
		}
	}
	n, err := strconv.Atoi(port)
	if !validHost(host) || err != nil || !validPort(n) {
		return xrayNode{}, noXrayNodes
	}
	server := map[string]any{"address": host, "port": n}
	xrayProtocol := protocol
	switch protocol {
	case "vless":
		if user == "" {
			return xrayNode{}, noXrayNodes
		}
		server["id"], server["encryption"], server["flow"] = user, firstName(options.Get("encryption"), "none"), options.Get("flow")
	case "vmess":
		if user == "" {
			return xrayNode{}, noXrayNodes
		}
		aid, _ := strconv.Atoi(options.Get("aid"))
		server["id"], server["alterId"], server["security"] = user, aid, firstName(options.Get("scy"), "auto")
	case "trojan":
		if password != "" {
			user += ":" + password
		}
		if user == "" {
			return xrayNode{}, noXrayNodes
		}
		server["password"], server["flow"] = user, options.Get("flow")
		tlsDefault = true
	case "ss":
		if options.Get("plugin") != "" {
			return xrayNode{}, noXrayNodes
		}
		if password == "" {
			if decoded, err := decodeShareBase64(user); err == nil {
				user, password, _ = strings.Cut(string(decoded), ":")
			}
		}
		if user == "" || password == "" {
			return xrayNode{}, noXrayNodes
		}
		xrayProtocol, server["method"], server["password"] = "shadowsocks", user, password
	case "http", "https", "socks", "socks5":
		xrayProtocol = "http"
		tlsDefault = protocol == "https"
		if protocol == "socks" || protocol == "socks5" {
			xrayProtocol, protocol = "socks", "socks5"
		}
		if user != "" || password != "" {
			server["user"], server["pass"] = user, password
			server["users"] = []map[string]string{{"user": user, "pass": password}}
		}
	default:
		return xrayNode{}, noXrayNodes
	}
	// Current Xray uses flattened settings for these client outbounds.
	stream, err := xrayStream(options, host, tlsDefault)
	if err != nil {
		return xrayNode{}, err
	}
	security := stream["security"]
	if (security == "" || security == "none") &&
		(protocol == "trojan" || protocol == "vless" && server["encryption"] == "none") &&
		!xrayPrivateServer(host) {
		return xrayNode{}, xrayRequiresSecurity
	}
	return xrayNode{Name: firstName(name, strings.ToUpper(protocol)+" 节点"), Protocol: protocol, outbound: map[string]any{
		"tag": "proxy", "protocol": xrayProtocol, "settings": server, "streamSettings": stream,
	}}, nil
}

func xrayPrivateServer(host string) bool {
	if ip, err := netip.ParseAddr(host); err == nil {
		ip = ip.Unmap()
		return ip.IsPrivate() || ip.IsLoopback() || ip.IsLinkLocalUnicast()
	}
	// Match the internal domain suffixes accepted by the bundled Xray.
	if !strings.Contains(host, ".") && host[0] >= 'a' && host[0] <= 'z' {
		return true
	}
	for _, suffix := range []string{"lan", "localdomain", "example", "invalid", "localhost", "test", "local", "home.arpa", "internal"} {
		if host == suffix || strings.HasSuffix(host, "."+suffix) {
			return true
		}
	}
	return false
}

func shareNumber(value any) string {
	switch v := value.(type) {
	case string:
		return v
	case float64:
		return strconv.FormatFloat(v, 'f', -1, 64)
	default:
		return ""
	}
}

func xrayStream(q url.Values, host string, tlsDefault bool) (map[string]any, error) {
	network := strings.ToLower(firstName(q.Get("type"), "tcp"))
	transport := map[string]any{"network": network}
	switch network {
	case "tcp", "raw":
		if q.Get("headerType") == "http" {
			transport["tcpSettings"] = map[string]any{"header": map[string]any{
				"type": "http", "request": map[string]any{"path": []string{firstName(q.Get("path"), "/")},
					"headers": map[string]any{"Host": strings.Split(firstName(q.Get("host"), host), ",")}},
			}}
		}
	case "ws", "httpupgrade":
		transport[network+"Settings"] = map[string]any{"path": firstName(q.Get("path"), "/"), "host": q.Get("host")}
	case "grpc":
		transport["grpcSettings"] = map[string]any{"serviceName": q.Get("serviceName"), "authority": q.Get("authority"), "multiMode": q.Get("mode") == "multi"}
	case "xhttp", "splithttp":
		config := map[string]any{"host": q.Get("host"), "path": firstName(q.Get("path"), "/"), "mode": firstName(q.Get("mode"), "auto")}
		if raw := q.Get("extra"); raw != "" {
			var extras map[string]any
			if json.Unmarshal([]byte(raw), &extras) != nil {
				return nil, noXrayNodes
			}
			for _, key := range []string{"xPaddingBytes", "noGRPCHeader", "noSSEHeader", "scMaxEachPostBytes", "scMinPostsIntervalMs", "scMaxBufferedPosts", "scStreamUpServerSecs", "xmux"} {
				if value, ok := extras[key]; ok {
					config[key] = value
				}
			}
		}
		transport["xhttpSettings"] = config
	default:
		return nil, noXrayNodes
	}
	security := strings.ToLower(q.Get("security"))
	if security == "" && tlsDefault {
		security = "tls"
	}
	transport["security"] = security
	sni := firstName(q.Get("sni"), firstName(q.Get("peer"), host))
	switch security {
	case "", "none":
	case "tls":
		settings := map[string]any{"serverName": sni, "fingerprint": q.Get("fp"),
			"pinnedPeerCertSha256": q.Get("pcs"), "verifyPeerCertByName": q.Get("vcn")}
		if alpn := q.Get("alpn"); alpn != "" {
			settings["alpn"] = strings.Split(alpn, ",")
		}
		transport["tlsSettings"] = settings
	case "reality":
		key := firstName(q.Get("pbk"), q.Get("publicKey"))
		if key == "" {
			return nil, noXrayNodes
		}
		transport["realitySettings"] = map[string]any{"serverName": sni, "fingerprint": firstName(q.Get("fp"), "chrome"),
			"publicKey": key, "shortId": q.Get("sid"), "spiderX": q.Get("spx"), "mldsa65Verify": q.Get("pqv")}
	default:
		return nil, noXrayNodes
	}
	return transport, nil
}

func xrayInbound(proto string, port int) map[string]any {
	return map[string]any{
		"tag": proto, "protocol": proto, "listen": "127.0.0.1", "port": port,
		"sniffing": map[string]any{
			"enabled": true, "destOverride": []string{"http", "tls", "quic"}, "routeOnly": true,
		},
	}
}

func xrayRuntimeJSON(c Config, node xrayNode) ([]byte, error) {
	compiled, err := compileRules(c.Rules)
	if err != nil {
		return nil, err
	}
	if node.outbound == nil && c.Mode != "direct" {
		return nil, noXrayNodes
	}
	direct := map[string]any{"protocol": "freedom", "tag": "direct"}
	outbounds := []map[string]any{direct}
	localDomains := []string{"domain:localhost", "domain:local"}
	localIPs := []string{"0.0.0.0/8", "10.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16", "::/128", "::1/128", "fc00::/7", "fe80::/10"}
	routes := []map[string]any{xrayRoute("domain", localDomains, "direct"), xrayRoute("ip", localIPs, "direct")}
	switch c.Mode {
	case "global":
		outbounds = append(outbounds, node.outbound)
		routes = append(routes, xrayRoute("network", "tcp,udp", "proxy"))
	case "rule":
		outbounds = append(outbounds, node.outbound)
		routes = append(routes, xrayRules(compiled.direct, "direct")...)
		routes = append(routes, xrayRules(compiled.proxy, "proxy")...)
		if compiled.defaultProxy {
			routes = append(routes, xrayRoute("network", "tcp,udp", "proxy"))
		}
	}
	return json.MarshalIndent(map[string]any{
		"log":       map[string]any{"loglevel": "warning", "access": "none"},
		"inbounds":  []map[string]any{xrayInbound("http", c.HTTPPort), xrayInbound("socks", c.SOCKSPort)},
		"outbounds": outbounds, "routing": map[string]any{"domainStrategy": "AsIs", "rules": routes},
	}, "", "  ")
}

func xrayRoute(key string, value any, tag string) map[string]any {
	return map[string]any{"type": "field", key: value, "outboundTag": tag}
}

func xrayRules(set ruleset, tag string) []map[string]any {
	var domains, ips []string
	for host := range set.exact {
		if _, err := netip.ParseAddr(host); err == nil {
			ips = append(ips, host)
		} else {
			domains = append(domains, "full:"+host)
		}
	}
	for host := range set.suffix {
		domains = append(domains, "domain:"+host)
	}
	for _, prefix := range set.networks {
		ips = append(ips, prefix.String())
	}
	sort.Strings(domains)
	sort.Strings(ips)
	var routes []map[string]any
	if len(domains) > 0 {
		routes = append(routes, xrayRoute("domain", domains, tag))
	}
	if len(ips) > 0 {
		routes = append(routes, xrayRoute("ip", ips, tag))
	}
	return routes
}

func testProxyURL(port int) *url.URL {
	return &url.URL{Scheme: "http", Host: net.JoinHostPort("127.0.0.1", strconv.Itoa(port))}
}
