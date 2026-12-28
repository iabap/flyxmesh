package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"
)

type trafficRate struct {
	Up       int64 `json:"up"`
	Down     int64 `json:"down"`
	measured time.Time
}

func engineName(engine string) string {
	switch engine {
	case "https":
		return "内置 HTTPS"
	case "mihomo":
		return "Mihomo"
	case "singbox":
		return "sing-box"
	case "xray":
		return "Xray"
	}
	return ""
}

func coreBinaryName(engine string) string {
	if engine == "singbox" {
		return "sing-box"
	}
	return engine
}

func (a *app) coreDir() string {
	dir := filepath.Dir(a.path)
	if a.platform.exe != "" {
		dir = filepath.Dir(liveExecutablePath(a.platform.exe))
	}
	return filepath.Join(dir, "cores")
}

func (a *app) coreBinary(engine string) (string, error) {
	name := coreBinaryName(engine)
	if runtime.GOOS == "windows" {
		name += ".exe"
	}
	path := filepath.Join(a.coreDir(), name)
	if !profileExists(path) {
		return "", errors.New("未找到 cores/" + name + "，可切换至内置 HTTPS 或其他已安装内核")
	}
	return path, nil
}

const versionToken = `(v?[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}(?:-(?:alpha|beta|rc)[0-9.]{0,8})?)(?:[ \t\r]|$)`

var coreVersionPatterns = map[string]*regexp.Regexp{
	"mihomo":  regexp.MustCompile(`(?im)^[ \t]*(?:mihomo(?:[ \t]+meta)?|clash[ \t]+meta|meta)(?:[ \t]+version)?[ \t]+` + versionToken),
	"singbox": regexp.MustCompile(`(?im)^[ \t]*sing-box[ \t]+version[ \t]+` + versionToken),
	"xray":    regexp.MustCompile(`(?im)^[ \t]*xray(?:[ \t]+version)?[ \t]+` + versionToken),
}

func parseCoreVersion(engine, output string) string {
	if pattern := coreVersionPatterns[engine]; pattern != nil {
		if match := pattern.FindStringSubmatch(output); match != nil {
			return match[1]
		}
	}
	return ""
}

type coreVersionEntry struct {
	path    string
	size    int64
	modTime time.Time
	version string
}

func (e coreVersionEntry) matches(path string, info os.FileInfo) bool {
	return e.path == path && e.size == info.Size() && e.modTime.Equal(info.ModTime())
}

func (a *app) coreVersions(ctx context.Context) map[string]string {
	versions := map[string]string{"https": "内置"}
	type result struct{ engine, version string }
	results := make(chan result, 3)
	for _, engine := range []string{"mihomo", "singbox", "xray"} {
		go func() { results <- result{engine, a.probeCoreVersion(ctx, engine)} }()
	}
	for range cap(results) {
		result := <-results
		versions[result.engine] = result.version
	}
	return versions
}

func (a *app) probeCoreVersion(ctx context.Context, engine string) string {
	path, err := a.coreBinary(engine)
	if err != nil {
		return ""
	}
	path, err = filepath.Abs(path)
	if err != nil {
		return ""
	}
	info, err := os.Stat(path)
	if err != nil {
		return ""
	}
	a.coreVersionMu.Lock()
	cached := a.coreVersionCache[engine]
	a.coreVersionMu.Unlock()
	if cached.matches(path, info) {
		return cached.version
	}

	versionCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()
	arg := "version"
	if engine == "mihomo" {
		arg = "-v"
	}
	cmd := exec.CommandContext(versionCtx, path, arg)
	hideWindow(cmd)
	cmd.WaitDelay = 100 * time.Millisecond
	var output coreVersionOutput
	cmd.Stdout, cmd.Stderr = &output, &output
	var version string
	if err := cmd.Run(); err == nil {
		version = parseCoreVersion(engine, output.String())
	}
	if latest, err := os.Stat(path); version != "" && ctx.Err() == nil && err == nil {
		entry := coreVersionEntry{path: path, size: info.Size(), modTime: info.ModTime(), version: version}
		if entry.matches(path, latest) {
			a.coreVersionMu.Lock()
			if a.coreVersionCache == nil {
				a.coreVersionCache = make(map[string]coreVersionEntry)
			}
			a.coreVersionCache[engine] = entry
			a.coreVersionMu.Unlock()
		}
	}
	return version
}

type coreVersionOutput struct{ strings.Builder }

func (w *coreVersionOutput) Write(p []byte) (int, error) {
	// Keep only enough output for a version banner.
	if space := 4096 - w.Len(); space > 0 {
		_, _ = w.Builder.Write(p[:min(space, len(p))])
	}
	return len(p), nil
}

func (f Feed) clashVersion(engine string) string {
	if engine == "singbox" {
		return f.Singbox
	}
	return f.YAML
}

func (c Config) clashFeed(engine string) Feed {
	if feed, ok := c.feed(c.sourceID()); ok && feed.clashVersion(engine) != "" {
		return feed
	}
	return Feed{}
}

func (a *app) cachePath(id, version, ext string) string {
	return filepath.Join(filepath.Dir(a.path), "runtime", "profiles", id+"-"+version+ext)
}

// A source can be previewed without having the file required to launch the
// selected core. Only offer formats with their own cache and an installed core.
type engineOption struct {
	Installed  bool `json:"installed"`
	Configured bool `json:"configured"`
	Nodes      int  `json:"nodes,omitempty"`
}

// Both node lists have already had per-feed exclusions applied by /api/state.
func (a *app) engineOptions(c Config, xray []xrayNode) map[string]engineOption {
	id := c.sourceID()
	https := 0
	for _, p := range c.Profiles {
		if p.Feed == id {
			https++
		}
	}
	_, xrayErr := a.coreBinary("xray")
	options := map[string]engineOption{
		"https": {Installed: true, Configured: https > 0, Nodes: https},
		"xray":  {Installed: xrayErr == nil, Configured: len(xray) > 0, Nodes: len(xray)},
	}
	feed, _ := c.feed(id)
	for _, engine := range []string{"mihomo", "singbox"} {
		_, err := a.coreBinary(engine)
		path := a.clashFeedPath(engine, feed)
		options[engine] = engineOption{Installed: err == nil, Configured: path != "" && profileExists(path)}
	}
	return options
}

func (a *app) clashFeedPath(engine string, feed Feed) string {
	version, ext := feed.clashVersion(engine), ".yaml"
	if engine == "singbox" {
		ext = ".json"
	}
	if !safeProfileID(feed.ID) || !safeProfileID(version) {
		return ""
	}
	return a.cachePath(feed.ID, version, ext)
}

func (a *app) readClashFeed(engine string, feed Feed) ([]byte, error) {
	path := a.clashFeedPath(engine, feed)
	if path == "" {
		return nil, fmt.Errorf("请先导入并选择 %s 订阅", engineName(engine))
	}
	body, err := readProfileFile(path)
	if err != nil {
		return nil, fmt.Errorf("%s 订阅文件无法读取，请重新同步或导入", engineName(engine))
	}
	return body, nil
}

func readProfileFile(path string) ([]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	body, err := io.ReadAll(io.LimitReader(f, maxYAML+1))
	if len(body) > maxYAML {
		return nil, errors.New("订阅配置文件过大")
	}
	return body, err
}

func reservePorts(ports ...int) ([]net.Listener, error) {
	return reserveProxyPorts(false, 0, ports...)
}

type proxyPortConflict struct {
	port    int
	network string
}

func (e *proxyPortConflict) Error() string {
	return fmt.Sprintf("本地 %s 端口 %d 已被占用。请退出占用端口的应用，再重试启动。", e.network, e.port)
}

// Only the first proxyPortCount ports are data-plane listeners.
func reserveProxyPorts(allowLAN bool, proxyPortCount int, ports ...int) ([]net.Listener, error) {
	deadline := time.Now().Add(1500 * time.Millisecond)
	listeners := make([]net.Listener, 0, len(ports))
	for i, port := range ports {
		address := net.JoinHostPort(proxyListenHost(allowLAN && i < proxyPortCount), strconv.Itoa(port))
		for {
			listener, err := net.Listen("tcp4", address)
			network := "TCP"
			if err == nil && i < proxyPortCount && port != 0 {
				network = "UDP"
				var packet net.PacketConn
				packet, err = net.ListenPacket("udp4", address)
				if err == nil {
					_ = packet.Close()
				} else {
					_ = listener.Close()
				}
			}
			if err == nil {
				listeners = append(listeners, listener)
				break
			}
			remaining := time.Until(deadline)
			inUse := errors.Is(err, syscall.EADDRINUSE) ||
				runtime.GOOS == "windows" && errors.Is(err, syscall.Errno(10048)) // WSAEADDRINUSE
			if remaining <= 0 || !inUse {
				closeListeners(listeners)
				if inUse && i < proxyPortCount {
					return nil, &proxyPortConflict{port: port, network: network}
				}
				return nil, fmt.Errorf("无法监听本地 %s 端口 %d: %w", network, port, err)
			}
			time.Sleep(min(50*time.Millisecond, remaining))
		}
	}
	return listeners, nil
}

func listenerPort(listener net.Listener) int {
	return listener.Addr().(*net.TCPAddr).Port
}

func closeListeners(listeners []net.Listener) {
	for _, listener := range listeners {
		_ = listener.Close()
	}
}

func awaitCore(ctx context.Context, engine string, process *mihomoProcess, ready func(context.Context) bool) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	ticker := time.NewTicker(80 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-process.done:
			return fmt.Errorf("%s 启动失败，请检查节点配置和内核文件", engineName(engine))
		case <-ctx.Done():
			return fmt.Errorf("%s 启动超时或代理端口未就绪", engineName(engine))
		case <-ticker.C:
			if ready(ctx) {
				return nil
			}
		}
	}
}

func (a *app) filteredClashConfig(engine string, feed Feed) (map[string]any, error) {
	body, err := a.readClashFeed(engine, feed)
	if err != nil {
		return nil, err
	}
	parse, filter := readMihomoYAML, filterMihomoNodes
	if engine == "singbox" {
		parse, filter = readSingboxJSON, filterSingboxNodes
	}
	config, err := parse(body)
	if err == nil {
		_, err = filter(config, feed.ExcludeKeywords)
	}
	return config, err
}

func (a *app) offlineClashProxies(c Config) (map[string]mihomoProxy, error) {
	result := make(map[string]mihomoProxy)
	feed, _ := c.feed(c.sourceID())
	engine := c.Engine
	if engine == "singbox" && feed.Singbox == "" {
		engine = "mihomo"
	}
	if feed.clashVersion(engine) == "" {
		return result, nil
	}
	config, err := a.filteredClashConfig(engine, feed)
	if err != nil {
		return nil, err
	}
	nameKey, memberKey := "name", "proxies"
	keys := []string{"proxies", "proxy-groups"}
	if engine == "singbox" {
		keys, nameKey, memberKey = []string{"outbounds", "endpoints"}, "tag", "outbounds"
	}
	proxies := clashProxies(config)
	for _, key := range keys {
		list, _ := config[key].([]any)
		for _, item := range list {
			entry, _ := item.(map[string]any)
			name := stringField(entry, nameKey)
			if name == "" {
				continue
			}
			p := mihomoProxy{Type: clashGroupType(stringField(entry, "type"))}
			if key == "proxy-groups" {
				p.All = clashGroupMembers(entry, proxies)
			} else if engine == "singbox" {
				p.All = singboxStringList(entry[memberKey])
			}
			p.Now = groupCurrent(entry, p.All, c.XrayGroups[name])
			result[name] = p
		}
	}
	if engine == "mihomo" {
		for _, group := range result {
			for _, member := range group.All {
				if _, exists := result[member]; !exists {
					switch {
					case clashDirect(member):
						result[member] = mihomoProxy{Type: "Direct"}
					case clashReject(member):
						result[member] = mihomoProxy{Type: "Reject"}
					}
				}
			}
		}
	}
	return result, nil
}
