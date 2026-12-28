package diagnostics

import (
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestDelayRequiresDirect204(t *testing.T) {
	for _, status := range []int{200, 204, 301, 302, 403, 404, 502} {
		t.Run(fmt.Sprint(status), func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Host != "probe.test" {
					t.Errorf("unexpected destination %q", r.Host)
				}
				if status >= 300 && status < 400 {
					w.Header().Set("Location", "http://login.test/")
				}
				w.WriteHeader(status)
			}))
			defer server.Close()
			ms, err := TestHTTP(t.Context(), server.Listener.Addr().(*net.TCPAddr).Port, "http://probe.test/204")
			if (err == nil) != (status == 204) || (ms > 0) != (status == 204) {
				t.Fatalf("got %d ms, %v for HTTP %d", ms, err, status)
			}
		})
	}
}
