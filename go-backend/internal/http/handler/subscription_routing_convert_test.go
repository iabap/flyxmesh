package handler

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"go-backend/internal/kernel"
)

func TestRoutingConversionLimits(t *testing.T) {
	t.Setenv("PATH", t.TempDir())
	for _, v := range []struct{ format, body string }{
		{"unknown", "abc"}, {"srs", "not-binary"}, {"srs", "SRS" + strings.Repeat("x", 1<<20)}, {"mrs-domain", "SRS0"}, {"mrs-ipcidr", "\x28\xb5\x2f\xfd"},
	} {
		if _, err := convertRoutingBinary(t.Context(), v.format, v.body); err == nil {
			t.Errorf("accepted invalid or unavailable %s", v.format)
		}
	}
}

func TestRoutingNativeConversions(t *testing.T) {
	if os.Getenv("FLYX_CHECK_NATIVE_TEST") != "1" {
		t.Skip("requires local sing-box and mihomo")
	}
	for _, tc := range []struct {
		format, source, binary string
		args                   []string
		want                   string
	}{
		{"srs", `{"version":2,"rules":[{"domain":["only.example.org"]},{"domain_suffix":["all.example.org"]}]}`, "sing-box", []string{"rule-set", "compile", "-o", "in.srs", "source.json"}, "domain:only.example.org\nall.example.org\n"},
		{"mrs-domain", "only.example.org\n+.all.example.org\n", "mihomo", []string{"convert-ruleset", "domain", "text", "source.json", "in.srs"}, "domain:only.example.org\nall.example.org\n"},
		{"mrs-ipcidr", "203.0.113.0/24\n", "mihomo", []string{"convert-ruleset", "ipcidr", "text", "source.json", "in.srs"}, "203.0.113.0/24\n"},
	} {
		dir := t.TempDir()
		if err := os.WriteFile(filepath.Join(dir, "source.json"), []byte(tc.source), 0600); err != nil {
			t.Fatal(err)
		}
		cmd := exec.CommandContext(t.Context(), tc.binary, tc.args...)
		cmd.Dir = dir
		if err := cmd.Run(); err != nil {
			t.Fatalf("%s compile: %s", tc.format, err)
		}
		raw, err := os.ReadFile(filepath.Join(dir, "in.srs"))
		if err != nil {
			t.Fatal(err)
		}
		src, err := convertRoutingBinary(t.Context(), tc.format, string(raw))
		if err != nil {
			t.Fatal(err)
		}
		format := tc.format
		if format == "srs" {
			format = "singbox"
		}
		body, n, err := kernel.ParseRuleLibrary(format, src)
		if err != nil || n != strings.Count(tc.want, "\n") {
			t.Fatalf("%s parse %v %q", format, err, body)
		}
		for _, line := range strings.Fields(tc.want) {
			if !strings.Contains("\n"+body, "\n"+line+"\n") {
				t.Fatalf("%s lost %s in %q", format, line, body)
			}
		}
	}
}
