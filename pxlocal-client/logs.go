package main

import (
	"fmt"
	"regexp"
	"strings"
	"sync"
	"time"
)

type logEntry struct {
	At      time.Time `json:"at"`
	Level   string    `json:"level"`
	Target  string    `json:"target,omitempty"`
	Message string    `json:"message"`
}

type logBuffer struct {
	mu      sync.Mutex
	entries []logEntry
}

func (l *logBuffer) add(level, target, message string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	const capacity = 300
	if len(l.entries) == capacity {
		copy(l.entries, l.entries[1:])
		l.entries = l.entries[:capacity-1]
	}
	// Callers pass a hostname and a user-facing message, never request headers,
	// raw errors, URLs, or profile data.
	l.entries = append(l.entries, logEntry{time.Now(), level, target, message})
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

func (l *logBuffer) diagnostics(status, mode, engine string) string {
	var out strings.Builder
	fmt.Fprintf(&out, "%s\n状态 %s\n模式 %s\n内核 %s\n", appName, status, mode, engine)
	for _, e := range l.list() {
		target := ""
		if e.Target != "" {
			target = " [目标已隐藏]"
		}
		level := "INFO"
		switch e.Level {
		case "DIRECT", "PROXY", "ERROR", "WARN":
			level = e.Level
		}
		fmt.Fprintf(&out, "%s %s%s %s\n", e.At.Format(time.RFC3339), level, target, diagnosticMessage(e.Message))
	}
	return out.String()
}

var connectDiagnostic = regexp.MustCompile(`^上游拒绝 CONNECT（HTTP [1-5][0-9]{2}）$`)

func diagnosticMessage(message string) string {
	// Only fixed client messages and numeric HTTP status codes are exportable.
	switch message {
	case "已切换到 Mihomo 内核", "已切换到内置 HTTPS 内核", "已重新加载 Mihomo 订阅", "已直连", "已通过上游连接", "请选择上游节点", "直连失败",
		"节点 TLS 与 CONNECT 测试成功", "启动本地代理失败", "本地代理已启动", "本地代理已停止",
		"恢复 Windows 代理设置失败", "恢复原代理内核失败", "HTTP 监听中断", "SOCKS5 监听中断",
		"Mihomo 进程意外退出", "Mihomo 运行警告", "Mihomo 运行错误", "Mihomo 规则或节点提供者更新异常",
		"Mihomo DNS 请求异常", "Mihomo 上游连接异常":
		return message
	}
	if connectDiagnostic.MatchString(message) {
		return message
	}
	return "[详细信息已隐藏]"
}
