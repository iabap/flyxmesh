package flyxxray

import (
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
	"time"
)

// Keep the same local proxy address, but make each outbound answer differently.
// A successful Start alone doesn't prove the next request uses the new route.
func TestSwitchXrayExitOnSamePort(t *testing.T) {
	var targets []string
	for _, label := range []string{"first", "second"} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { io.WriteString(w, label) }))
		defer srv.Close()
		targets = append(targets, srv.Listener.Addr().String())
	}
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := l.Addr().(*net.TCPAddr)
	l.Close()
	proxy := &url.URL{Scheme: "http", Host: addr.String()}
	transport := &http.Transport{Proxy: http.ProxyURL(proxy), DisableKeepAlives: true}
	client := http.Client{Transport: transport, Timeout: 3 * time.Second}
	defer Stop()
	for i, want := range []string{"first", "second", "first"} {
		cfg := fmt.Sprintf(`{
   "log":{"access":"none","loglevel":"warning"},
   "inbounds":[{"tag":"http","protocol":"http","listen":"127.0.0.1","port":%d}],
   "outbounds":[{"tag":"proxy","protocol":"freedom","settings":{"redirect":%q}}]
  }`, addr.Port, targets[i%2])
		if err := Start(cfg); err != nil {
			t.Fatal(err)
		}
		resp, err := client.Get("http://exit.invalid/")
		if err != nil {
			t.Fatal(err)
		}
		body, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil || string(body) != want {
			t.Fatalf("switch %d: got %q, want %q, error %v", i, body, want, err)
		}
	}
}
