package flyxsingbox

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"sync"

	"flyxcore/internal/diagnostics"
	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/option"
	singjson "github.com/sagernet/sing/common/json"
)

func Version() string { return "v1.14.7" }

func TestOutboundDelay(outboundJSON, testURL string, timeoutMS int) (int, error) {
	ctx, cancel, err := diagnostics.ProbeContext(testURL, timeoutMS)
	if err != nil {
		return 0, err
	}
	defer cancel()
	var outbound map[string]any
	if err = json.Unmarshal([]byte(outboundJSON), &outbound); err != nil {
		return 0, err
	}
	if outbound == nil {
		return 0, fmt.Errorf("expected a sing-box outbound object")
	}
	const tag = "flyx-delay"
	outbound["tag"] = tag
	session, err := startDiagnosticProxy(ctx, []map[string]any{outbound})
	if err != nil {
		return 0, err
	}
	defer session.Close()
	return diagnostics.TestHTTP(ctx, session.Port(tag), testURL)
}

type DiagnosticSession struct {
	instance *box.Box
	ports    map[string]int
	once     sync.Once
}

func StartDiagnosticProxy(outboundsJSON string) (*DiagnosticSession, error) {
	var outbounds []map[string]any
	if err := json.Unmarshal([]byte(outboundsJSON), &outbounds); err != nil {
		return nil, err
	}
	return startDiagnosticProxy(context.Background(), outbounds)
}

func startDiagnosticProxy(ctx context.Context, outbounds []map[string]any) (*DiagnosticSession, error) {
	if len(outbounds) < 1 || len(outbounds) > 32 {
		return nil, fmt.Errorf("sing-box diagnostics require 1 to 32 outbounds")
	}
	ports := make(map[string]int, len(outbounds))
	var reservations []*net.TCPListener
	closeReservations := func() {
		for _, listener := range reservations {
			_ = listener.Close()
		}
		reservations = nil
	}
	defer closeReservations()
	var inbounds, rules []map[string]any
	for index, outbound := range outbounds {
		tag, _ := outbound["tag"].(string)
		if tag == "" || ports[tag] != 0 {
			return nil, fmt.Errorf("sing-box diagnostics require distinct outbound tags")
		}
		listener, port, err := diagnostics.ReservePort()
		if err != nil {
			return nil, err
		}
		reservations = append(reservations, listener)
		ports[tag] = port
		inboundTag := fmt.Sprintf("flyx-diagnostic-%d", index)
		inbounds = append(inbounds, map[string]any{"type": "mixed", "tag": inboundTag, "listen": "127.0.0.1", "listen_port": port})
		rules = append(rules, map[string]any{"inbound": inboundTag, "action": "route", "outbound": tag})
	}
	const dnsTag = "flyx-diagnostic-dns"
	content, err := json.Marshal(map[string]any{
		"log":       map[string]any{"disabled": true},
		"inbounds":  inbounds,
		"outbounds": outbounds,
		"dns":       map[string]any{"servers": []map[string]string{{"type": "local", "tag": dnsTag}}, "final": dnsTag},
		"route":     map[string]any{"rules": rules, "default_domain_resolver": dnsTag},
	})
	if err != nil {
		return nil, err
	}
	ctx = include.Context(ctx)
	options, err := singjson.UnmarshalExtendedContext[option.Options](ctx, content)
	if err != nil {
		return nil, err
	}
	instance, err := box.New(box.Options{Context: ctx, Options: options})
	if err != nil {
		return nil, err
	}
	closeReservations()
	if err = instance.Start(); err != nil {
		_ = instance.Close()
		return nil, err
	}
	return &DiagnosticSession{instance: instance, ports: ports}, nil
}

func (s *DiagnosticSession) Port(tag string) int { return s.ports[tag] }

func (s *DiagnosticSession) PortsJSON() string {
	data, _ := json.Marshal(s.ports)
	return string(data)
}

func (s *DiagnosticSession) Close() {
	s.once.Do(func() { _ = s.instance.Close() })
}
