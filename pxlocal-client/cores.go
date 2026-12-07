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
	"time"
)

type trafficRate struct {
	Up   int64 `json:"up"`
	Down int64 `json:"down"`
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

func (a *app) coreBinary(engine string) (string, error) {
	name := coreBinaryName(engine)
	if runtime.GOOS == "windows" {
		name += ".exe"
	}
	path := filepath.Join(filepath.Dir(a.path), "cores", name)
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
	if latest, err := os.Stat(path); ctx.Err() == nil && err == nil {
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

func (a *app) readClashFeed(engine string, feed Feed) ([]byte, error) {
	version, ext := feed.clashVersion(engine), ".yaml"
	if engine == "singbox" {
		ext = ".json"
	}
	if !safeProfileID(feed.ID) || !safeProfileID(version) {
		return nil, fmt.Errorf("请先导入并选择 %s 订阅", engineName(engine))
	}
	body, err := readProfileFile(a.cachePath(feed.ID, version, ext))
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

// Only the first proxyPortCount ports are data-plane listeners.
func reserveProxyPorts(allowLAN bool, proxyPortCount int, ports ...int) ([]net.Listener, error) {
	deadline := time.Now().Add(1500 * time.Millisecond)
	listeners := make([]net.Listener, 0, len(ports))
	for i, port := range ports {
		address := net.JoinHostPort(proxyListenHost(allowLAN && i < proxyPortCount), strconv.Itoa(port))
		for {
			listener, err := net.Listen("tcp4", address)
			if err == nil {
				listeners = append(listeners, listener)
				break
			}
			remaining := time.Until(deadline)
			if remaining <= 0 {
				closeListeners(listeners)
				return nil, fmt.Errorf("无法分配本地代理端口 %d", port)
			}
			time.Sleep(min(50*time.Millisecond, remaining))
		}
	}
	return listeners, nil
}

func portAvailable(allowLAN bool, port int) bool {
	if !validPort(port) {
		return false
	}
	hosts := []string{"127.0.0.1"}
	if allowLAN {
		hosts = append(hosts, "0.0.0.0")
	}
	for _, host := range hosts {
		addr := net.JoinHostPort(host, strconv.Itoa(port))
		l, err := net.Listen("tcp4", addr)
		if err != nil {
			return false
		}
		_ = l.Close()
		u, err := net.ListenPacket("udp4", addr)
		if err != nil {
			return false
		}
		_ = u.Close()
	}
	return true
}

func resolveAvailableProxyPort(allowLAN bool, preferred int, exclude ...int) (int, error) {
	excluded := func(p int) bool {
		for _, item := range exclude {
			if p == item {
				return true
			}
		}
		return false
	}
	if validPort(preferred) && !excluded(preferred) && portAvailable(allowLAN, preferred) {
		return preferred, nil
	}
	host := proxyListenHost(allowLAN)
	for range 32 {
		l, err := net.Listen("tcp4", net.JoinHostPort(host, "0"))
		if err != nil {
			return 0, err
		}
		candidate := listenerPort(l)
		_ = l.Close()
		if !excluded(candidate) && portAvailable(allowLAN, candidate) {
			return candidate, nil
		}
	}
	return 0, fmt.Errorf("无法分配可用本地代理端口")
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
	body, err := a.readClashFeed(engine, feed)
	if err != nil {
		return nil, err
	}
	var config map[string]any
	nameKey, memberKey := "name", "proxies"
	keys := []string{"proxies", "proxy-groups"}
	if engine == "singbox" {
		config, err = readSingboxJSON(body)
		keys, nameKey, memberKey = []string{"outbounds", "endpoints"}, "tag", "outbounds"
	} else {
		config, err = readMihomoYAML(body)
	}
	if err != nil {
		return nil, err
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
