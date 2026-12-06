package flyxxray

import (
	"bytes"
	"encoding/json"
	"fmt"
	"sync"

	"flyxcore/internal/diagnostics"
	"github.com/xtls/xray-core/core"
	_ "github.com/xtls/xray-core/main/distro/all"
)

var runtimeState struct {
	sync.Mutex
	instance *core.Instance
}

func Version() string { return "v26.11.9" }

func Start(configJSON string) error {
	runtimeState.Lock()
	defer runtimeState.Unlock()
	diagnostics.LimitMemory()
	config, err := core.LoadConfig("json", bytes.NewBufferString(configJSON))
	if err != nil {
		return err
	}
	if old := runtimeState.instance; old != nil {
		runtimeState.instance = nil
		if err := old.Close(); err != nil {
			return err
		}
	}
	runtimeState.instance, err = startInstance(config)
	return err
}

func Stop() {
	runtimeState.Lock()
	defer runtimeState.Unlock()
	if runtimeState.instance != nil {
		_ = runtimeState.instance.Close()
		runtimeState.instance = nil
	}
}

func TestDelay(configJSON, testURL string, timeoutMS int) (int, error) {
	ctx, cancel, err := diagnostics.ProbeContext(testURL, timeoutMS)
	if err != nil {
		return 0, err
	}
	defer cancel()
	session, err := StartDiagnosticProxy(configJSON)
	if err != nil {
		return 0, err
	}
	defer session.Close()
	return diagnostics.TestHTTP(ctx, session.Port(), testURL)
}

type DiagnosticProxy struct {
	instance *core.Instance
	port     int
	once     sync.Once
}

func StartDiagnosticProxy(configJSON string) (*DiagnosticProxy, error) {
	var input struct {
		Outbounds []json.RawMessage `json:"outbounds"`
	}
	if err := json.Unmarshal([]byte(configJSON), &input); err != nil {
		return nil, err
	}
	if len(input.Outbounds) != 1 {
		return nil, fmt.Errorf("Xray diagnostics require a single outbound")
	}
	reservation, port, err := diagnostics.ReservePort()
	if err != nil {
		return nil, err
	}
	defer reservation.Close()
	content, err := json.Marshal(map[string]any{
		"log":       map[string]string{"loglevel": "warning", "access": "none"},
		"inbounds":  []map[string]any{{"listen": "127.0.0.1", "port": port, "protocol": "http"}},
		"outbounds": input.Outbounds,
	})
	if err != nil {
		return nil, err
	}
	config, err := core.LoadConfig("json", bytes.NewReader(content))
	if err != nil {
		return nil, err
	}
	_ = reservation.Close()
	instance, err := startInstance(config)
	if err != nil {
		return nil, err
	}
	return &DiagnosticProxy{instance: instance, port: port}, nil
}

func (p *DiagnosticProxy) Port() int { return p.port }

func (p *DiagnosticProxy) Close() {
	p.once.Do(func() { _ = p.instance.Close() })
}

// Keep the instance available for cleanup even if a feature fails to start.
func startInstance(config *core.Config) (*core.Instance, error) {
	instance, err := core.New(config)
	if err != nil {
		return nil, err
	}
	if err = instance.Start(); err != nil {
		_ = instance.Close()
		return nil, err
	}
	return instance, nil
}
