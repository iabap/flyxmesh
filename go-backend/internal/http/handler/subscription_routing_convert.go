package handler

import (
	"context"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

func runRoutingTool(ctx context.Context, dir, path string, args ...string) error {
	cmd := exec.CommandContext(ctx, path, args...)
	cmd.Dir = dir
	cmd.Env = []string{"HOME=" + dir, "TMPDIR=" + dir, "GOMAXPROCS=2", "GOMEMLIMIT=192MiB"}
	return cmd.Run()
}

// Binary files stay outside the panel process. The CLI is local and fixed,
// the URL and file name from the source never become command arguments.
// Apply exactly the same literal-only parser as for source files afterwards.
func convertRoutingBinary(ctx context.Context, format, body string) (string, error) {
	const maxBinary = 1 << 20
	if len(body) > maxBinary {
		return "", errText("二进制规则库不能超过 1 MiB")
	}
	var binary, magic string
	var args []string
	switch format {
	case "srs":
		binary, magic = "sing-box", "SRS"
		args = []string{"rule-set", "decompile", "-o", "output", "input.srs"}
	case "mrs-domain", "mrs-ipcidr":
		binary, magic = "mihomo", "\x28\xb5\x2f\xfd"
		args = []string{"convert-ruleset", strings.TrimPrefix(format, "mrs-"), "mrs", "input.mrs", "output"}
	default:
		return "", errText("不支持的二进制规则类型")
	}
	if !strings.HasPrefix(body, magic) {
		return "", errText("二进制规则文件格式不匹配")
	}
	path, err := exec.LookPath(binary)
	if err != nil || !filepath.IsAbs(path) {
		return "", errText("请在面板安装 " + binary + "，或使用文本规则库")
	}
	select {
	case routingChecks <- struct{}{}:
		defer func() { <-routingChecks }()
	case <-ctx.Done():
		return "", errText("规则转换已取消")
	}
	dir, err := os.MkdirTemp("", "flyx-rules-*")
	if err != nil {
		return "", errText("无法创建规则转换目录")
	}
	defer os.RemoveAll(dir)
	filename := "input.mrs"
	if format == "srs" {
		filename = "input.srs"
	}
	if os.WriteFile(filepath.Join(dir, filename), []byte(body), 0600) != nil {
		return "", errText("写入规则失败")
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	if err := runRoutingTool(ctx, dir, path, args...); err != nil {
		return "", errText("转换失败，请检查内核版本、规则格式和类型")
	}
	out, err := os.Open(filepath.Join(dir, "output"))
	if err != nil {
		return "", errText("规则转换未生成结果")
	}
	defer out.Close()
	src, err := io.ReadAll(io.LimitReader(out, maxSubscriptionBytes+1))
	if err != nil || len(src) > maxSubscriptionBytes {
		return "", errText("展开后的规则文件无效或超过 5 MiB")
	}
	return string(src), nil
}
