package kernel

import (
	"encoding/json"
	"strings"
)

// PxLocalSubscription is optional metadata in the version 1 desktop export.
type PxLocalSubscription struct {
	UploadBytes         int64    `json:"upload_bytes"`
	DownloadBytes       int64    `json:"download_bytes"`
	TotalBytes          int64    `json:"total_bytes"`
	ExpireTime          int64    `json:"expire_time"` // Unix seconds; zero means no expiry.
	UpdateIntervalHours int      `json:"update_interval_hours"`
	Notices             []string `json:"notices,omitempty"`
}

type pxLocalNode struct {
	Protocol string `json:"protocol,omitempty"`
	LineType string `json:"line_type,omitempty"`
	Name     string `json:"name"`
	Host     string `json:"host"`
	Port     int    `json:"port"`
	SNI      string `json:"sni"`
	Username string `json:"username"`
	Password string `json:"password"`
	Insecure bool   `json:"insecure"`
}

func pxLocalProfile(endpoints []Endpoint, opts SubOptions) (string, error) {
	profile := struct {
		Version      int                  `json:"version"`
		Name         string               `json:"name"`
		Nodes        []pxLocalNode        `json:"nodes"`
		Subscription *PxLocalSubscription `json:"subscription,omitempty"`
	}{1, firstNonEmptyString(opts.ProfileName, "FLYX"), make([]pxLocalNode, 0), opts.PxLocalSubscription}
	for _, endpoint := range endpoints {
		// PxLocal dials each proxy independently and cannot use client-side chains.
		if endpoint.ChainRole == ChainRoleLanding || endpoint.Host == "" || endpoint.Port < 1 || endpoint.Port > 65535 {
			continue
		}
		p := endpoint.Proxy
		if p == nil {
			p, _ = clientProxy(endpoint)
		}
		if p.Type() != "http" || !p.flag("tls") || p.network() != "tcp" || p.str("dialer-proxy") != "" {
			continue
		}
		p = p.forEndpoint(endpoint)
		line := "direct"
		switch {
		case endpoint.StaticProxyBindingID > 0:
			line = "static_proxy"
		case endpoint.RelayID > 0:
			line = "relay"
		case endpoint.SourceID > 0:
			line = "subscription_source"
		}
		profile.Nodes = append(profile.Nodes, pxLocalNode{
			Protocol: "https", LineType: line, Name: endpoint.Name, Host: strings.Trim(endpoint.Host, "[]"), Port: endpoint.Port,
			SNI: p.serverName(), Username: p.str("username"), Password: p.str("password"),
			Insecure: p.flag("skip-cert-verify"),
		})
	}
	body, err := json.MarshalIndent(profile, "", "  ")
	return string(body), err
}
