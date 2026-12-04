package main

import (
	"bytes"
	"errors"
	"io"
	"os"
	"path/filepath"
	"runtime"

	"go.yaml.in/yaml/v3"
)

func readMihomoYAML(body []byte) (map[string]any, error) {
	config := make(map[string]any)
	d := yaml.NewDecoder(bytes.NewReader(stripBOM(body)))
	if len(body) > maxYAML || d.Decode(&config) != nil || d.Decode(new(any)) != io.EOF {
		return nil, errors.New("需要一份有效的 Clash/Mihomo YAML 配置")
	}
	for _, key := range []string{"proxies", "proxy-groups", "proxy-providers", "rules", "rule-providers"} {
		if _, exists := config[key]; exists {
			return config, nil
		}
	}
	return nil, errors.New("YAML 中未找到 Mihomo 节点、策略组或规则")
}

func mihomoRuntimeYAML(body []byte, c Config, controller, secret string) ([]byte, error) {
	imported, err := readMihomoYAML(body)
	if err != nil {
		return nil, err
	}
	// Keep routing configuration and rebuild all listener and controller settings.
	config := make(map[string]any)
	for _, key := range []string{
		"proxies", "proxy-groups", "proxy-providers", "rules", "rule-providers", "sub-rules",
		"hosts", "dns", "ipv6", "unified-delay", "tcp-concurrent", "geodata-mode",
		"geodata-loader", "geosite-matcher", "find-process-mode", "global-client-fingerprint", "sniffer",
	} {
		if value, exists := imported[key]; exists {
			config[key] = value
		}
	}
	if dns, ok := config["dns"].(map[string]any); ok {
		delete(dns, "listen")
	}
	for _, key := range []string{"proxy-providers", "rule-providers"} {
		if providers, ok := config[key].(map[string]any); ok {
			for name, value := range providers {
				provider, ok := value.(map[string]any)
				if !ok {
					continue
				}
				switch provider["type"] {
				case "http":
					provider["path"] = filepath.ToSlash(filepath.Join(key, feedID("", name)))
				case "inline":
					delete(provider, "path")
				default:
					return nil, errors.New("Mihomo 订阅不允许引用本地文件 provider")
				}
			}
		}
	}
	config["port"], config["socks-port"] = c.HTTPPort, c.SOCKSPort
	config["bind-address"], config["allow-lan"] = "127.0.0.1", false
	config["mode"], config["log-level"] = c.Mode, "info"
	config["external-controller"], config["secret"] = controller, secret
	config["tun"] = map[string]any{"enable": false}
	config["profile"] = map[string]any{"store-selected": true}
	return yaml.Marshal(config)
}

func (a *app) profilePath(f Feed) string {
	return filepath.Join(filepath.Dir(a.path), "runtime", "profiles", f.ID+"-"+f.YAML+".yaml")
}

func safeProfileID(id string) bool {
	if len(id) != 32 {
		return false
	}
	for _, c := range id {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

func (a *app) mihomoBinary() (string, error) {
	name := "mihomo"
	if runtime.GOOS == "windows" {
		name += ".exe"
	}
	path := filepath.Join(filepath.Dir(a.path), "cores", name)
	if stat, err := os.Stat(path); err != nil || !stat.Mode().IsRegular() {
		return "", errors.New("未找到 cores/" + name + "，可切换至内置 HTTPS")
	}
	return path, nil
}
