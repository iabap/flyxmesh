package flyxmihomo

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net"
	"os"
	"strconv"
	"sync"

	"flyxcore/internal/diagnostics"
	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/inbound"
	N "github.com/metacubex/mihomo/common/net"
	"github.com/metacubex/mihomo/common/utils"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/hub/route"
	"github.com/metacubex/mihomo/listener"
	inboundHTTP "github.com/metacubex/mihomo/listener/http"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
	"go.yaml.in/yaml/v3"
)

var runtimeState struct {
	sync.Mutex
	running bool
}

func Version() string { return "v1.19.34" }

func Start(homeDir, configYAML string) error {
	runtimeState.Lock()
	defer runtimeState.Unlock()
	if runtimeState.running {
		return fmt.Errorf("Mihomo is already running")
	}
	if homeDir == "" || configYAML == "" {
		return fmt.Errorf("Mihomo requires a home directory and configuration")
	}
	if err := os.MkdirAll(homeDir, 0700); err != nil {
		return err
	}
	diagnostics.LimitMemory()
	C.SetHomeDir(homeDir)
	route.SetEmbedMode(true)
	if err := hub.Parse([]byte(configYAML)); err != nil {
		return err
	}
	runtimeState.running = true
	return nil
}

func Reload(configYAML string) error {
	runtimeState.Lock()
	defer runtimeState.Unlock()
	if !runtimeState.running {
		return fmt.Errorf("Mihomo is stopped")
	}
	if configYAML == "" {
		return fmt.Errorf("Mihomo configuration is empty")
	}
	return hub.Parse([]byte(configYAML))
}

func Stop() {
	runtimeState.Lock()
	defer runtimeState.Unlock()
	if !runtimeState.running {
		return
	}
	tunnel.OnSuspend()
	route.ReCreateServer(&route.Config{})
	executor.Shutdown()
	// Upstream Shutdown cleans up TUN. The embedded HTTP and SOCKS listeners
	// must release their ports before another core can bind them.
	listener.ReCreateMixed(0, tunnel.Tunnel)
	listener.ReCreateHTTP(0, tunnel.Tunnel)
	listener.ReCreateSocks(0, tunnel.Tunnel)
	listener.PatchInboundListeners(nil, tunnel.Tunnel, true)
	statistic.DefaultManager.Range(func(connection statistic.Tracker) bool {
		_ = connection.Close()
		return true
	})
	for _, provider := range tunnel.Providers() {
		if closer, ok := provider.(io.Closer); ok {
			_ = closer.Close()
		}
	}
	for _, provider := range tunnel.RuleProviders() {
		if closer, ok := provider.(io.Closer); ok {
			_ = closer.Close()
		}
	}
	for _, proxy := range tunnel.Proxies() {
		_ = proxy.Close()
	}
	tunnel.UpdateProxies(nil, nil)
	tunnel.UpdateRules(nil, nil, nil)
	runtimeState.running = false
}

func TestDelay(configYAML, proxyName, testURL string, timeoutMS int) (int, error) {
	ctx, cancel, err := diagnostics.ProbeContext(testURL, timeoutMS)
	if err != nil {
		return 0, err
	}
	defer cancel()
	proxy, err := parseProxy(configYAML, proxyName)
	if err != nil {
		return 0, err
	}
	defer proxy.Close()
	expected, err := utils.NewUnsignedRanges[uint16]("200-399")
	if err != nil {
		return 0, err
	}
	delay, err := proxy.URLTest(ctx, testURL, expected)
	if err == nil && !proxy.AliveForTestUrl(testURL) {
		err = fmt.Errorf("Mihomo delay probe returned an unsuccessful HTTP status")
	}
	if err != nil {
		return 0, err
	}
	return int(delay), nil
}

func parseProxy(configYAML, name string) (C.Proxy, error) {
	var config struct {
		Proxies []map[string]any `yaml:"proxies"`
	}
	decoder := yaml.NewDecoder(bytes.NewBufferString(configYAML))
	if err := decoder.Decode(&config); err != nil {
		return nil, err
	}
	if err := decoder.Decode(new(any)); err != io.EOF {
		return nil, fmt.Errorf("expected one Mihomo proxy document")
	}
	for _, proxy := range config.Proxies {
		if proxy["name"] == name {
			if proxy["dialer-proxy"] != nil {
				return nil, fmt.Errorf("isolated Mihomo tests require a standalone outbound")
			}
			return adapter.ParseProxy(proxy)
		}
	}
	return nil, fmt.Errorf("Mihomo proxy %q was not found", name)
}

type DiagnosticProxy struct {
	listener *inboundHTTP.Listener
	port     int
	proxy    C.Proxy
	cancel   context.CancelFunc
	once     sync.Once
}

func StartEphemeralProxy(configYAML, proxyName string) (*DiagnosticProxy, error) {
	proxy, err := parseProxy(configYAML, proxyName)
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithCancel(context.Background())
	listener, err := inboundHTTP.NewWithAuthenticate(diagnostics.LoopbackAddress(0), diagnosticTunnel{ctx, proxy}, false,
		inbound.WithInName("flyx-diagnostic"))
	if err != nil {
		cancel()
		_ = proxy.Close()
		return nil, err
	}
	_, addressPort, _ := net.SplitHostPort(listener.Address())
	port, _ := strconv.Atoi(addressPort)
	return &DiagnosticProxy{listener: listener, port: port, proxy: proxy, cancel: cancel}, nil
}

func (p *DiagnosticProxy) Port() int { return p.port }

func (p *DiagnosticProxy) Close() {
	p.once.Do(func() {
		p.cancel()
		_ = p.listener.Close()
		_ = p.proxy.Close()
	})
}

type diagnosticTunnel struct {
	ctx   context.Context
	proxy C.Proxy
}

func (t diagnosticTunnel) HandleTCPConn(conn net.Conn, metadata *C.Metadata) {
	defer conn.Close()
	upstream, err := t.proxy.DialContext(t.ctx, metadata)
	if err == nil {
		defer upstream.Close()
		_ = N.RelayContext(t.ctx, conn, upstream)
	}
}

func (t diagnosticTunnel) HandleUDPPacket(packet C.UDPPacket, _ *C.Metadata) { packet.Drop() }
func (t diagnosticTunnel) NatTable() C.NatTable                              { return nil }
