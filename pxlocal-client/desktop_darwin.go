//go:build darwin && cgo

package main

/*
#cgo CFLAGS: -x objective-c -fobjc-arc
#cgo LDFLAGS: -framework Cocoa -framework WebKit
#include <libproc.h>
#include <stdint.h>
#include <stdlib.h>

void flyxDesktopRun(uintptr_t handle, const char *url, const char *theme, int minimized);
void flyxDesktopShow(void);
void flyxDesktopStop(void);
void flyxDesktopSetTheme(const char *theme);
void flyxDesktopShowTray(int running, int switching);
void flyxDesktopAlert(const char *message);
int flyxClashPartyPID(void);
int flyxQuitClashParty(int pid, const char *bundlePath);
*/
import "C"

import (
	"context"
	"os"
	"path/filepath"
	"runtime"
	"runtime/cgo"
	"time"
	"unsafe"
)

func init() { runtime.LockOSThread() }

func liveExecutablePath(fallback string) string {
	if path := darwinProcessPath(os.Getpid()); path != "" {
		return path
	}
	return fallback
}

func darwinProcessPath(pid int) string {
	var path [C.PROC_PIDPATHINFO_MAXSIZE]C.char
	if C.proc_pidpath(C.int(pid), unsafe.Pointer(&path[0]), C.uint32_t(len(path))) > 0 {
		if current := C.GoString(&path[0]); filepath.IsAbs(current) {
			return current
		}
	}
	return ""
}

func quitClashParty(pid int, bundle string) bool {
	path := C.CString(bundle)
	defer C.free(unsafe.Pointer(path))
	return C.flyxQuitClashParty(C.int(pid), path) != 0
}

func clashPartyPID() int { return int(C.flyxClashPartyPID()) }

type darwinDesktop struct {
	ctx  context.Context
	app  *app
	quit func()
}

func runDesktop(ctx context.Context, a *app, url string, minimized bool, quit func()) error {
	ctx, cancel := context.WithCancel(ctx)
	d := &darwinDesktop{ctx: ctx, app: a, quit: quit}
	handle := cgo.NewHandle(d)
	defer handle.Delete()
	cfg, _ := a.routing()
	done := make(chan struct{})
	go func() {
		defer close(done)
		d.watch(cfg.Theme)
	}()

	address, theme := C.CString(url), C.CString(cfg.Theme)
	defer C.free(unsafe.Pointer(address))
	defer C.free(unsafe.Pointer(theme))
	var hidden C.int
	if minimized {
		hidden = 1
	}
	C.flyxDesktopRun(C.uintptr_t(handle), address, theme, hidden)
	cancel()
	<-done
	return nil
}

func (d *darwinDesktop) watch(theme string) {
	ticker := time.NewTicker(150 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-d.ctx.Done():
			C.flyxDesktopStop()
			return
		case <-darwinReopen:
			C.flyxDesktopShow()
		case <-ticker.C:
			d.app.mu.Lock()
			next := d.app.cfg.Theme
			d.app.mu.Unlock()
			if next != theme {
				theme = next
				value := C.CString(theme)
				C.flyxDesktopSetTheme(value)
				C.free(unsafe.Pointer(value))
			}
		}
	}
}

//export goDarwinPrepareTray
func goDarwinPrepareTray(handle C.uintptr_t) {
	d := cgo.Handle(handle).Value().(*darwinDesktop)
	d.app.mu.Lock()
	var running, switching C.int
	if d.app.run != nil {
		running = 1
	}
	if d.app.switching || d.app.closing {
		switching = 1
	}
	d.app.mu.Unlock()
	if d.ctx.Err() == nil {
		C.flyxDesktopShowTray(running, switching)
	}
}

//export goDarwinSetRunning
func goDarwinSetRunning(handle C.uintptr_t, running C.int) {
	d := cgo.Handle(handle).Value().(*darwinDesktop)
	go func() {
		if d.ctx.Err() != nil {
			return
		}
		if err := d.app.setRunning(running != 0); err != nil && d.ctx.Err() == nil {
			message := C.CString(displayError(err))
			C.flyxDesktopAlert(message)
			C.free(unsafe.Pointer(message))
		}
	}()
}

//export goDarwinQuit
func goDarwinQuit(handle C.uintptr_t) {
	d := cgo.Handle(handle).Value().(*darwinDesktop)
	go d.quit()
}
