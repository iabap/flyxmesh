package main

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"net/url"
	"slices"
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
	noXrayNodes          = errors.New("未找到 Xray 兼容节点（VLESS、VMess、Trojan、SS、SOCKS5）")
	xrayRequiresSecurity = errors.New("当前 Xray 版本要求公网 VLESS 或 Trojan 节点使用 TLS、REALITY 或 VLESS 加密")
)

func shareLinkText(body []byte) (string, error) {
	if len(body) > maxYAML {
		return "", errors.New("Xray 订阅文件过大")
	}
	text := strings.TrimSpace(string(stripBOM(body)))
	if !strings.Contains(text, "://") {
		decoded, err := decodeShareBase64(text)
		if err != nil {
			return "", noXrayNodes
		}
		text = string(stripBOM(decoded))
	}
	return text, nil
}

// The panel may legitimately return no links, or only links for other
// engines. Do not confuse an error page or malformed content with that case.
func validFLYXShareList(body []byte) bool {
	text, err := shareLinkText(body)
	if err != nil {
		return false
	}
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		u, err := url.Parse(line)
		if err != nil || u.User == nil || u.User.Username() == "" || !validHost(canonicalHost(u.Hostname())) {
			return false
		}
		port, err := strconv.Atoi(u.Port())
		if err != nil || !validPort(port) {
			return false
		}
		switch u.Scheme {
		case "hysteria2", "hy2", "anytls":
		case "tuic", "naive+https":
			if password, _ := u.User.Password(); password == "" {
				return false
			}
		case "vless", "trojan":
			if _, err := parseXrayURI(line); err != nil && !errors.Is(err, xrayRequiresSecurity) {
				return false
			}
		case "ss":
			options := u.Query()
			if options.Get("plugin") == "" {
				return false
			}
			// Xray cannot use the plugin. Still validate the underlying
			// Shadowsocks link before allowing it to replace the old cache.
			options.Del("plugin")
			u.RawQuery = options.Encode()
			if _, err := parseXrayURI(u.String()); err != nil {
				return false
			}
		default:
			return false
		}
	}
	return true
}

func parseXraySubscription(body []byte, feed string) ([]xrayNode, error) {
	text, err := shareLinkText(body)
	if err != nil {
		return nil, err
	}
	return parseXrayList(text, feed)
}

func parseXrayList(text, feed string) ([]xrayNode, error) {
	var nodes []xrayNode
	var rejectedSecurity bool
	seen := make(map[string]bool)
	for line := range strings.SplitSeq(text, "\n") {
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
	if port == "" && (protocol == "socks" || protocol == "socks5") {
		port = "1080"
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
	case "socks", "socks5":
		xrayProtocol, protocol = "socks", "socks5"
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

func xrayInbound(proto string, port int, allowLAN bool) map[string]any {
	return map[string]any{
		"tag": proto, "protocol": proto, "listen": proxyListenHost(allowLAN), "port": port,
		"sniffing": map[string]any{
			"enabled": true, "destOverride": []string{"http", "tls", "quic"}, "routeOnly": true,
		},
	}
}

func xrayRuntimeJSON(c Config, compiled rules, node xrayNode, metricsAddress string) ([]byte, error) {
	return buildXrayRuntimeJSON(c, compiled, node, metricsAddress, nil)
}

func buildXrayRuntimeJSON(c Config, compiled rules, node xrayNode, metricsAddress string, policy *xrayRouting) ([]byte, error) {
	feed, _ := c.feed(c.sourceID())
	if node.outbound == nil && c.Mode != "direct" && policy == nil {
		if len(feed.ExcludeKeywords) == 0 {
			return nil, noXrayNodes
		}
		node.outbound = map[string]any{"protocol": "blackhole", "tag": "proxy"}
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
		if policy != nil {
			outbounds = append(outbounds, policy.outbounds...)
			// The standalone selection is also used in global mode and by the
			// tray. Validate it during reload even if no rule currently uses it.
			if node.outbound != nil && !slices.ContainsFunc(policy.outbounds, func(outbound map[string]any) bool {
				return outbound["tag"] == xrayNodeTag(node)
			}) {
				outbounds = append(outbounds, xrayTaggedOutbound(node))
			}
			ruleRoutes, hasReject := xrayPolicyRules(policy)
			routes = append(routes, ruleRoutes...)
			if hasReject {
				outbounds = append(outbounds, map[string]any{"protocol": "blackhole", "tag": "reject"})
			}
			break
		}
		outbounds = append(outbounds, node.outbound)
		ordered := make([]compiledRule, 0, len(compiled.custom)+len(compiled.feed))
		ordered = append(ordered, compiled.custom...)
		ordered = append(ordered, compiled.feed...)
		ruleRoutes, hasReject := xrayOrderedRules(ordered)
		if hasReject || compiled.defaultAction == "reject" {
			outbounds = append(outbounds, map[string]any{"protocol": "blackhole", "tag": "reject"})
		}
		routes = append(routes, ruleRoutes...)
		if compiled.defaultAction == "proxy" || compiled.defaultAction == "reject" {
			routes = append(routes, xrayRoute("network", "tcp,udp", compiled.defaultAction))
		}
	}
	config := map[string]any{
		"log":       map[string]any{"loglevel": "warning", "access": "none"},
		"inbounds":  []map[string]any{xrayInbound("http", c.HTTPPort, c.AllowLAN), xrayInbound("socks", c.SOCKSPort, c.AllowLAN)},
		"outbounds": outbounds, "routing": map[string]any{"domainStrategy": "AsIs", "rules": routes},
	}
	if policy != nil && len(policy.balancers) != 0 {
		config["routing"].(map[string]any)["balancers"] = policy.balancers
		config["observatory"] = map[string]any{
			"subjectSelector": policy.subjects, "probeURL": effectiveDelayURL(c.DelayTestURL),
			"probeInterval": "3m", "enableConcurrency": true,
		}
	}
	if metricsAddress != "" {
		config["metrics"] = map[string]any{"listen": metricsAddress}
		config["stats"] = map[string]any{}
		config["policy"] = map[string]any{"system": map[string]bool{
			"statsInboundUplink": true, "statsInboundDownlink": true,
		}}
	}
	return json.MarshalIndent(config, "", "  ")
}

func xrayRoute(key string, value any, tag string) map[string]any {
	return map[string]any{"type": "field", key: value, "outboundTag": tag}
}

func xrayOrderedRules(items []compiledRule) ([]map[string]any, bool) {
	var routes []map[string]any
	hasReject := false
	var curKey, curTag string
	var curValues []string
	flush := func() {
		if len(curValues) > 0 {
			routes = append(routes, xrayRoute(curKey, curValues, curTag))
			curValues = nil
		}
	}
	for _, item := range items {
		tag := item.action
		key, val := xrayRuleCondition(item)
		if key == "" {
			continue
		}
		if tag == "reject" {
			hasReject = true
		}
		if key != curKey || tag != curTag {
			flush()
			curKey, curTag = key, tag
		}
		curValues = append(curValues, val)
	}
	flush()
	return routes, hasReject
}

func xrayRuleCondition(item compiledRule) (key, value string) {
	switch item.kind {
	case "domain":
		return "domain", "full:" + item.value
	case "domain_suffix":
		return "domain", "domain:" + item.value
	case "domain_keyword":
		return "domain", "keyword:" + item.value
	case "ip_cidr":
		return "ip", item.prefix.String()
	case "geosite", "geoip":
		if item.geo != nil {
			if item.kind == "geosite" {
				return "domain", item.value
			}
			return "ip", item.value
		}
	}
	return "", ""
}

func xrayPolicyRules(policy *xrayRouting) ([]map[string]any, bool) {
	var routes []map[string]any
	hasReject := false
	add := func(key string, value any, target xrayTarget) {
		tagField := "outboundTag"
		if target.balancer {
			tagField = "balancerTag"
		}
		routes = append(routes, map[string]any{"type": "field", key: value, tagField: target.tag})
		hasReject = hasReject || target.tag == "reject"
	}
	for _, list := range [][]compiledRule{policy.compiled.custom, policy.compiled.feed} {
		for _, item := range list {
			if key, value := xrayRuleCondition(item); key != "" {
				add(key, []string{value}, policy.ruleTarget(item))
			}
		}
	}
	add("network", "tcp,udp", policy.fallback)
	return routes, hasReject
}

func testProxyURL(port int) *url.URL {
	return &url.URL{Scheme: "http", Host: net.JoinHostPort("127.0.0.1", strconv.Itoa(port))}
}
