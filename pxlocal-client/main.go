package main

//go:generate go run github.com/tc-hib/go-winres@v0.3.3 make --in winres.json --arch amd64

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"
)

const appName = "FlyxMesh"

var (
	appVersion = "dev"
	appVariant = "full"
)

func main() {
	minimized := flag.Bool("minimized", false, "只驻留托盘")
	waitRestart := flag.Bool("wait-restart", false, "等待旧进程退出后重启")
	flag.Parse()
	if err := run(*minimized, *waitRestart); err != nil {
		reportError(displayError(err))
		os.Exit(1)
	}
}

func run(minimized, waitRestart bool) error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	exe = liveExecutablePath(exe)
	dataDir, err := clientDataDir(exe)
	if err != nil {
		return err
	}
	release, err := lockInstance(dataDir, minimized, waitRestart)
	if err != nil {
		return err
	}
	if release == nil {
		return nil // The running instance handled this launch.
	}
	defer release()

	if err := migrateClientData(exe, dataDir); err != nil {
		return fmt.Errorf("迁移旧版配置失败: %w", err)
	}
	path := filepath.Join(dataDir, "pxlocal.json")
	platform := platform{exe: exe, backupPath: filepath.Join(dataDir, "proxy-backup.json")}
	if err := platform.apply(Settings{}, ""); err != nil {
		return err
	}
	cfg, err := loadConfig(path)
	if err != nil {
		return fmt.Errorf("无法读取配置文件 %s: %w", path, err)
	}
	if err := cfg.validate(); err != nil {
		return err
	}

	listener, err := listenControl(cfg)
	if err != nil {
		return fmt.Errorf("无法打开本地控制页: %w", err)
	}
	defer listener.Close()
	a := &app{
		cfg: cfg, path: path, platform: platform,
		probes: make(map[string]probeResult), controlPort: listener.Addr().(*net.TCPAddr).Port,
	}
	a.readUpdateResult()
	a.migrateSingboxRuleKeys(&a.cfg)
	a.rules = a.compileEffectiveRules(a.cfg)
	a.startFailover(a.probeFailoverNode)
	if cfg.Settings.AutoStart {
		if err := platform.autoStart(true); err != nil {
			a.logs.add("ERROR", "", fmt.Sprintf("更新开机自启失败: %v", err))
		}
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	go a.syncFeeds(ctx)
	token := uniqueID()
	address := listener.Addr().String()
	controlURL := "http://" + address + "/#" + token
	server := &http.Server{
		Handler:           a.controlHandler(address, token, cancel),
		ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 15 * time.Second, IdleTimeout: 30 * time.Second,
	}
	failed := make(chan error, 1)
	go func() { failed <- server.Serve(listener) }()
	// Keep the controls available when a proxy port is already occupied.
	_ = a.setRunning(true)
	desktopCtx, closeDesktop := context.WithCancel(context.Background())
	stopped := make(chan error, 1)
	go func() {
		var serveErr error
		select {
		case <-ctx.Done():
		case serveErr = <-failed:
		}
		_ = server.Close()
		stopErr := a.shutdown()
		closeDesktop()
		if errors.Is(serveErr, http.ErrServerClosed) {
			serveErr = nil
		}
		stopped <- errors.Join(serveErr, stopErr)
	}()
	desktopErr := runDesktop(desktopCtx, a, controlURL, minimized, cancel)
	cancel()
	return errors.Join(desktopErr, <-stopped)
}

// Keep any conflicting socket open until another ephemeral port is assigned.
func listenControl(cfg Config) (net.Listener, error) {
	for {
		listener, err := net.Listen("tcp4", localAddress(0))
		if err != nil {
			return nil, err
		}
		port := listener.Addr().(*net.TCPAddr).Port
		if port != cfg.HTTPPort && port != cfg.SOCKSPort {
			return listener, nil
		}
		defer listener.Close()
	}
}
