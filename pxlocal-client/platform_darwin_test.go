//go:build darwin

package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"testing"
)

func TestDarwinInstanceLockRecordsPID(t *testing.T) {
	dir := t.TempDir()
	release, err := lockInstance(dir, false, false)
	if err != nil || release == nil {
		t.Fatalf("could not lock a new directory: %v", err)
	}
	defer func() {
		if release != nil {
			release()
		}
	}()
	path := filepath.Join(dir, ".pxlocal.lock")
	want := fmt.Sprintln(os.Getpid())
	// Closing another descriptor for a file in this process would release the
	// POSIX lock, so read it from a child as a second launch would.
	if got, err := exec.Command("/bin/cat", path).Output(); err != nil || string(got) != want {
		t.Fatalf("lock PID = %q, %v; want %q", got, err, want)
	}
	release()
	release = nil
	if got, err := os.ReadFile(path); err != nil || len(got) != 0 {
		t.Fatalf("lock PID after release = %q, %v", got, err)
	}
}

func TestParseDarwinNetworksetup(t *testing.T) {
	services := "An asterisk (*) denotes that a network service is disabled.\r\n" +
		"Wi-Fi\r\n*Work VPN\nBluetooth PAN\nBluetooth DUN\nThunderbolt Bridge\niPhone USB\nFireWire\nUSB Ethernet\n"
	if names := darwinNetworkServices(services); !slices.Equal(names, []string{"Wi-Fi", "USB Ethernet"}) {
		t.Fatalf("unexpected services: %v", names)
	}
	output := "Enabled: No\nServer: 2001:db8::1\nPort: 8443\nAuthenticated Proxy Enabled: 1"
	want := darwinProxy{Server: "2001:db8::1", Port: 8443, Authenticated: true}
	if got, err := parseDarwinProxy(output); err != nil || got != want {
		t.Fatalf("unexpected parsed proxy: %+v, %v", got, err)
	}
	if _, err := parseDarwinProxy("Enabled: No\nPort: 0"); err == nil {
		t.Fatal("incomplete proxy data accepted")
	}
	if domains := darwinBypassDomains("There aren't any bypass domains set on Wi-Fi.", "Wi-Fi"); len(domains) != 0 {
		t.Fatalf("expected an empty bypass list, got %v", domains)
	}
	if got := darwinProxyBypass([]string{"*.local", "corp.invalid", "LOCALHOST"}, "corp.invalid;<LOCAL>;foo.invalid;[::1]"); !reflect.DeepEqual(got,
		[]string{"*.local", "corp.invalid", "LOCALHOST", "127.0.0.1", "[::1]", "169.254/16", "foo.invalid"}) {
		t.Fatalf("unexpected merged bypass list: %v", got)
	}
}

type fakeDarwinNetwork struct {
	services map[string]darwinServiceProxy
	fail     func(args []string) bool
	writes   int
}

func (m *fakeDarwinNetwork) run(args ...string) (string, error) {
	command := args[0]
	if command == "-listallnetworkservices" {
		return "An asterisk (*) denotes that a network service is disabled.\nWi-Fi\n*Disabled\nBluetooth PAN\nUSB Ethernet\n", nil
	}
	service, ok := m.services[args[1]]
	if !ok {
		return "** Error: Unable to find item in network database.", nil
	}
	if m.fail != nil && m.fail(args) {
		return "** Error: simulated write failure", nil
	}
	proxy := &service.Web
	if strings.Contains(command, "securewebproxy") {
		proxy = &service.Secure
	}
	switch command {
	case "-getwebproxy", "-getsecurewebproxy":
		enabled, auth := "No", 0
		if proxy.Enabled {
			enabled = "Yes"
		}
		if proxy.Authenticated {
			auth = 1
		}
		return fmt.Sprintf("Enabled: %s\nServer: %s\nPort: %d\nAuthenticated Proxy Enabled: %d\n", enabled, proxy.Server, proxy.Port, auth), nil
	case "-getproxybypassdomains":
		if len(service.Bypass) == 0 {
			return "There aren't any bypass domains set on " + service.Service + ".", nil
		}
		return strings.Join(service.Bypass, "\n"), nil
	case "-setwebproxy", "-setsecurewebproxy":
		if len(args) != 5 || args[4] != "off" {
			return "", errors.New("expected explicit unauthenticated proxy")
		}
		port, err := strconv.Atoi(args[3])
		if err != nil {
			return "", err
		}
		*proxy = darwinProxy{Enabled: true, Server: args[2], Port: port}
	case "-setwebproxystate", "-setsecurewebproxystate":
		proxy.Enabled = args[2] == "on"
	case "-setproxybypassdomains":
		service.Bypass = nil
		if !slices.Equal(args[2:], []string{"Empty"}) {
			service.Bypass = slices.Clone(args[2:])
		}
	default:
		return "", fmt.Errorf("unexpected networksetup command %q", command)
	}
	m.writes++
	m.services[args[1]] = service
	return "", nil
}

func testDarwinNetwork(t *testing.T) (platform, *fakeDarwinNetwork, darwinServiceProxy, darwinServiceProxy) {
	t.Helper()
	p := platform{backupPath: filepath.Join(t.TempDir(), "proxy-backup.json")}
	wifi := darwinServiceProxy{
		Service: "Wi-Fi",
		Web:     darwinProxy{Enabled: true, Server: "http-proxy.invalid", Port: 8181},
		Secure:  darwinProxy{Server: "secure-proxy.invalid", Port: 8443},
		Bypass:  []string{"*.local", "legacy.invalid", "legacy.invalid"},
	}
	ethernet := darwinServiceProxy{Service: "USB Ethernet"}
	m := &fakeDarwinNetwork{services: map[string]darwinServiceProxy{wifi.Service: wifi, ethernet.Service: ethernet}}
	original := runNetworksetup
	t.Cleanup(func() { runNetworksetup = original })
	runNetworksetup = func(args ...string) (string, error) {
		if strings.HasPrefix(args[0], "-set") {
			if info, err := os.Stat(p.backupPath); err != nil || info.Mode().Perm() != 0o600 {
				t.Fatalf("proxy changed before the private backup was committed: %v", err)
			}
		}
		return m.run(args...)
	}
	return p, m, wifi, ethernet
}

func TestDarwinProxyBackupLifecycle(t *testing.T) {
	p, m, wifi, ethernet := testDarwinNetwork(t)
	settings := Settings{SystemProxy: true, ProxyBypass: "<local>;one.invalid"}
	if err := p.apply(settings, "127.0.0.1:7890"); err != nil {
		t.Fatal(err)
	}
	before, err := os.ReadFile(p.backupPath)
	if err != nil {
		t.Fatal(err)
	}
	if got := m.services[wifi.Service]; got.Web != (darwinProxy{Enabled: true, Server: "127.0.0.1", Port: 7890}) ||
		got.Web != got.Secure || !slices.Equal(got.Bypass, []string{"*.local", "legacy.invalid", "localhost", "127.0.0.1", "[::1]", "169.254/16", "one.invalid"}) {
		t.Fatalf("incorrect applied wifi proxy: %+v", got)
	}
	settings.ProxyBypass = "two.invalid"
	if err := p.apply(settings, "[::1]:7891"); err != nil {
		t.Fatal(err)
	}
	after, err := os.ReadFile(p.backupPath)
	if err != nil || string(after) != string(before) {
		t.Fatalf("prechange backup was overwritten: %v", err)
	}
	if got := m.services[ethernet.Service]; got.Secure.Server != "::1" || got.Secure.Port != 7891 ||
		!slices.Contains(got.Bypass, "two.invalid") || slices.Contains(got.Bypass, "one.invalid") {
		t.Fatalf("incorrect reapplied Ethernet proxy: %+v", got)
	}
	m.fail = func(args []string) bool { return args[0] == "-setsecurewebproxy" && args[1] == wifi.Service }
	if err := p.apply(Settings{}, ""); err == nil {
		t.Fatal("restore failure was ignored")
	}
	if _, err := os.Stat(p.backupPath); err != nil {
		t.Fatalf("backup lost after failed restore: %v", err)
	}
	if got := m.services[ethernet.Service]; !reflect.DeepEqual(got, ethernet) {
		t.Fatalf("restore skipped the remaining service: %+v", got)
	}
	m.fail = nil
	if err := p.apply(Settings{}, ""); err != nil {
		t.Fatal(err)
	}
	if got := m.services[wifi.Service]; !reflect.DeepEqual(got, wifi) {
		t.Fatalf("original proxy not restored: %+v", got)
	}
	if _, err := os.Stat(p.backupPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("restore did not remove the backup: %v", err)
	}
}

func TestDarwinProxyFailedApplyAndAuthenticatedProxy(t *testing.T) {
	p, m, wifi, ethernet := testDarwinNetwork(t)
	settings := Settings{SystemProxy: true}
	m.fail = func(args []string) bool {
		return args[0] == "-setwebproxy" && args[1] == ethernet.Service && args[2] == "127.0.0.1"
	}
	if err := p.apply(settings, "127.0.0.1:7890"); err == nil {
		t.Fatal("apply failure was ignored")
	}
	if !reflect.DeepEqual(m.services[wifi.Service], wifi) || !reflect.DeepEqual(m.services[ethernet.Service], ethernet) {
		t.Fatalf("failed apply did not restore the original services: %+v", m.services)
	}
	if _, err := os.Stat(p.backupPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("backup was retained after successful rollback: %v", err)
	}
	ethernet.Secure.Authenticated = true
	m.services[ethernet.Service] = ethernet
	m.writes = 0
	if err := p.apply(settings, "127.0.0.1:7890"); err == nil || m.writes != 0 {
		t.Fatalf("authenticated proxy must abort the operation before writing: %v, writes=%d", err, m.writes)
	}
}
