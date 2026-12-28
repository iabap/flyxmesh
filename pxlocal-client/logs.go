package main

import (
	"errors"
	"fmt"
	"regexp"
	"strings"
	"sync"
	"time"
)

type logEntry struct {
	At              time.Time `json:"at"`
	Level           string    `json:"level"`
	Target          string    `json:"target,omitempty"`
	Message         string    `json:"message"`
	route           siteRoute
	destinationPort string
	connectionError string
}

type logBuffer struct {
	mu      sync.Mutex
	entries []logEntry
}

func (l *logBuffer) add(level, target, message string) {
	l.addEntry(logEntry{At: time.Now(), Level: level, Target: target, Message: message})
}

func (l *logBuffer) addEntry(entry logEntry) {
	if entry.Level != "DIRECT" && entry.Level != "PROXY" {
		entry.Message = redactDetail(entry.Message)
		if entry.connectionError != "" {
			entry.connectionError = redactDetail(entry.connectionError)
		}
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	const capacity = 300
	if len(l.entries) == capacity {
		copy(l.entries, l.entries[1:])
		l.entries = l.entries[:capacity-1]
	}
	// Callers pass a hostname and a user-facing message, never request headers,
	// raw errors, URLs, or profile data.
	l.entries = append(l.entries, entry)
}

func (l *logBuffer) list() []logEntry {
	l.mu.Lock()
	defer l.mu.Unlock()
	return append([]logEntry{}, l.entries...)
}

func (l *logBuffer) clear() {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.entries = nil
}

func (l *logBuffer) diagnostics(status, mode, engine string, versions map[string]string) string {
	var out strings.Builder
	fmt.Fprintf(&out, "%s\n状态 %s\n模式 %s\n内核 %s\n", appName, status, mode, engine)
	for _, core := range []string{"https", "mihomo", "singbox", "xray"} {
		if version := versions[core]; version != "" {
			fmt.Fprintf(&out, "%s 版本 %s\n", engineName(core), version)
		}
	}
	for _, e := range l.list() {
		if e.Target != "" || e.Level == "DIRECT" || e.Level == "PROXY" {
			continue
		}
		level := "INFO"
		switch e.Level {
		case "ERROR", "WARN":
			level = e.Level
		}
		fmt.Fprintf(&out, "%s %s %s\n", e.At.Format(time.RFC3339), level, diagnosticMessage(e.Message))
	}
	return out.String()
}

var connectDiagnostic = regexp.MustCompile(`^上游拒绝 CONNECT（HTTP [1-5][0-9]{2}）$`)

func diagnosticMessage(message string) string {
	// Only fixed client messages and numeric HTTP status codes are exportable.
	switch message {
	case "已切换到 Mihomo 内核", "已切换到 sing-box 内核", "已切换到 Xray 内核", "已切换到内置 HTTPS 内核",
		"已重新加载 Mihomo 订阅", "已重新加载 Mihomo 配置", "已重新加载 sing-box 配置", "已重新加载 Xray 配置", "已直连", "已通过上游连接", "请选择上游节点", "直连失败",
		"节点 TLS 与 CONNECT 测试成功", "启动本地代理失败", "本地代理已启动", "本地代理已停止",
		"恢复 Windows 代理设置失败", "恢复原代理内核失败", "HTTP 监听中断", "SOCKS5 监听中断",
		"Mihomo 进程意外退出", "sing-box 进程意外退出", "Xray 进程意外退出", "Mihomo 运行警告", "Mihomo 运行错误", "Mihomo 规则或节点提供者更新异常",
		"Mihomo DNS 请求异常", "Mihomo 上游连接异常":
		return message
	}
	if connectDiagnostic.MatchString(message) {
		return message
	}
	return "[详细信息已隐藏]"
}

// Only recognized labels and error classes are copied out of core messages.
func coreLogSummary(engine, payload string, proxies map[string]mihomoProxy) string {
	lower := strings.ToLower(payload)
	area := "连接异常"
	switch {
	case strings.Contains(lower, "provider") || strings.Contains(lower, "rule-set"):
		area = "提供者更新异常"
	case strings.Contains(lower, "dns"):
		area = "DNS 请求异常"
	}
	message := engine + " " + area + " · " + coreErrorReason(lower)
	var name string
	for label := range proxies {
		if len(label) <= len(name) || !safeCoreLabel.MatchString(label) || sensitiveCoreLabel.MatchString(label) {
			continue
		}
		if strings.Contains(payload, "["+label+"]") || strings.Contains(payload, "["+label+" ") ||
			strings.Contains(payload, "/"+label+"[") || strings.Contains(payload, " "+label+" error:") ||
			strings.Contains(payload, "dial "+label+" ") || strings.Contains(payload, "dial "+label+"(") ||
			strings.Contains(payload, "("+label+")") {
			name = label
		}
	}
	if name != "" {
		message += " · " + name
		if kind := strings.ToLower(proxies[name].Type); safeCoreProtocol.MatchString(kind) {
			message += " (" + strings.ToUpper(kind) + ")"
		}
	}
	return message
}

func coreProbeError(engine string, err error) error {
	return errors.New(engine + " 节点穿透测速失败 · " + coreErrorReason(strings.ToLower(err.Error())))
}

func coreErrorReason(lower string) string {
	for _, item := range coreErrorClasses {
		if strings.Contains(lower, item.pattern) {
			return item.label
		}
	}
	return "其他错误"
}

var (
	safeCoreLabel      = regexp.MustCompile(`^[\p{L}\p{N}\p{S}.*+()/ _-]{1,64}$`)
	sensitiveCoreLabel = regexp.MustCompile(`(?i)secret|pass(word)?|token|credential|authorization|[a-z0-9_\-]{20,}`)
	safeCoreProtocol   = regexp.MustCompile(`^(vless|vmess|trojan|hysteria2?|anytls|http|https|ss|shadowsocks|socks5?|selector|urltest|tuic|wireguard|direct)$`)
	coreErrorClasses   = []struct{ pattern, label string }{
		{"407", "407 Proxy Authentication Required"},
		{"connection refused", "connection refused"},
		{"connection reset", "connection reset"},
		{"timeout", "timeout"},
		{"deadline exceeded", "timeout"},
		{"tls", "TLS"},
		{"x509", "TLS 证书"},
		{"eof", "EOF"},
		{"no such host", "域名解析失败"},
		{"network is unreachable", "网络不可达"},
	}
)
