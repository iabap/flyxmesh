package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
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

func (f Feed) clashVersion(engine string) string {
	if engine == "singbox" {
		return f.Singbox
	}
	return f.YAML
}

func (c Config) clashFeed(engine string) Feed {
	id := c.MihomoFeed
	if engine == "singbox" {
		id = c.SingboxFeed
	}
	if feed, ok := c.feed(id); ok && feed.clashVersion(engine) != "" {
		return feed
	}
	for _, feed := range c.Feeds {
		if feed.clashVersion(engine) != "" {
			return feed
		}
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
	deadline := time.Now().Add(1500 * time.Millisecond)
	listeners := make([]net.Listener, 0, len(ports))
	for _, port := range ports {
		for {
			listener, err := net.Listen("tcp4", localAddress(port))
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
	feed := c.clashFeed(c.Engine)
	if feed.ID == "" {
		return result, nil
	}
	body, err := a.readClashFeed(c.Engine, feed)
	if err != nil {
		return nil, err
	}
	var config map[string]any
	nameKey, memberKey := "name", "proxies"
	keys := []string{"proxies", "proxy-groups"}
	if c.Engine == "singbox" {
		config, err = readSingboxJSON(body)
		keys, nameKey, memberKey = []string{"outbounds", "endpoints"}, "tag", "outbounds"
	} else {
		config, err = readMihomoYAML(body)
	}
	if err != nil {
		return nil, err
	}
	for _, key := range keys {
		list, _ := config[key].([]any)
		for _, item := range list {
			entry, _ := item.(map[string]any)
			name := stringField(entry, nameKey)
			if name == "" {
				continue
			}
			p := mihomoProxy{Type: stringField(entry, "type"), Now: stringField(entry, "default")}
			if p.Type == "select" {
				p.Type = "Selector"
			}
			members, _ := entry[memberKey].([]any)
			for _, member := range members {
				if value, ok := member.(string); ok {
					p.All = append(p.All, value)
				}
			}
			result[name] = p
		}
	}
	return result, nil
}
