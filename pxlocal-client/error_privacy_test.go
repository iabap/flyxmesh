package main

import (
	"errors"
	"net/http"
	"path/filepath"
	"strings"
	"testing"
	"time"
	"unicode/utf8"
)

func TestDesktopDisplayErrorPrivacy(t *testing.T) {
	for _, text := range []string{
		`Get "https://sam:LEAK@host.example/v1/(LEAK)/feed?auth=LEAK#LEAK": HTTP 403`,
		"导入失败：trojan://LEAK@host.example:443?security=tls#LEAK",
		"Proxy-Authorization: Custom LEAK; two=LEAK\r\nSet-Cookie: a=LEAK; b=LEAK\nHTTP 401",
		`{"api-key":"LEAK","password":"bad \" LEAK","private_key":"LEAK word","username":"LEAK"}`,
		"账号：LEAK 密码 = 'LEAK word' uuid=LEAK; user=LEAK&access_token=LEAK",
		"bad response Basic TEVBSw== Bearer LEAK+leak/sig==",
		"invalid node 77ddffdd-b9bb-43b2-9295-ac9282a72475",
		"error refresh_token=\"LEAK " + strings.Repeat("界", 5000),
	} {
		got := redactDetail(text)
		if !utf8.ValidString(got) || len(got) > 8300 || strings.Contains(got, "LEAK") ||
			strings.Contains(got, "TEVBSw") || strings.Contains(got, "77ddffdd") ||
			strings.Contains(got, "host.example") || !strings.Contains(got, "已隐藏") {
			t.Errorf("secret in error: %q", got)
		}
		if again := redactDetail(got); again != got {
			t.Errorf("redaction changed on replay: %q => %q", got, again)
		}
	}
	for _, message := range []string{"HTTP 端口 7890 正在使用", "节点 TLS 握手失败", "上游拒绝 CONNECT（HTTP 407）", "应答：未设置密码", "订阅同步超时，请重试"} {
		if got := redactDetail(message); got != message {
			t.Fatalf("lost diagnostic details: %s", got)
		}
	}
}

func TestDesktopFaultProbeLogAndLegacySyncPrivacy(t *testing.T) {
	const link = "https://example.test/LEAK?key=LEAK"
	err := errors.New("订阅同步失败：Get \"" + link + "\": HTTP 403")
	a := &app{path: filepath.Join(t.TempDir(), "config.json"), cfg: defaults(), fault: err}
	a.logs.addEntry(logEntry{Level: "ERROR", Message: err.Error(), connectionError: err.Error()})
	a.cfg.Feeds = []Feed{{ID: uniqueID(), URL: link, SyncError: err.Error()}}
	if e := writeJSON(a.path, a.cfg); e != nil {
		t.Fatal(e)
	}
	c, e := loadConfig(a.path)
	if e != nil || len(c.Feeds) != 1 || c.Feeds[0].URL != link {
		t.Fatalf("configured URL changed: %v", e)
	}
	entry := a.logs.list()[0]
	res := desktopControlRequest(a, http.MethodGet, "/api/status", "")
	for _, value := range []string{res.Body.String(), measuredProbe(time.Second, err).Error, entry.Message, entry.connectionError, c.Feeds[0].SyncError} {
		if strings.Contains(value, "LEAK") || !strings.Contains(value, "HTTP 403") {
			t.Errorf("unsafe or unusable feedback: %s", value)
		}
	}
}
