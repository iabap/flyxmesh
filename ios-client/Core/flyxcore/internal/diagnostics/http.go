package diagnostics

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"runtime/debug"
	"strconv"
	"time"
)

func LimitMemory() {
	debug.SetMemoryLimit(36 << 20)
	debug.SetGCPercent(20)
}

func ProbeContext(testURL string, timeoutMS int) (context.Context, context.CancelFunc, error) {
	url, err := url.Parse(testURL)
	if err != nil || url.Hostname() == "" || url.User != nil || (url.Scheme != "http" && url.Scheme != "https") {
		return nil, nil, fmt.Errorf("expected an HTTP or HTTPS test URL")
	}
	if timeoutMS < 1 || timeoutMS > 60000 {
		return nil, nil, fmt.Errorf("delay timeout must be between 1 and 60000 milliseconds")
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(timeoutMS)*time.Millisecond)
	return ctx, cancel, nil
}

func LoopbackAddress(port int) string {
	return net.JoinHostPort("127.0.0.1", strconv.Itoa(port))
}

func ReservePort() (*net.TCPListener, int, error) {
	listener, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		return nil, 0, err
	}
	return listener, listener.Addr().(*net.TCPAddr).Port, nil
}

func TestHTTP(ctx context.Context, port int, testURL string) (int, error) {
	proxy := &url.URL{Scheme: "http", Host: LoopbackAddress(port)}
	transport := &http.Transport{Proxy: http.ProxyURL(proxy), DisableKeepAlives: true}
	defer transport.CloseIdleConnections()
	client := &http.Client{
		Transport: transport,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, testURL, nil)
	if err != nil {
		return 0, err
	}
	start := time.Now()
	response, err := client.Do(request)
	if err != nil {
		return 0, err
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 400 {
		return 0, fmt.Errorf("delay probe returned HTTP %d", response.StatusCode)
	}
	return max(1, int(time.Since(start).Milliseconds())), nil
}
