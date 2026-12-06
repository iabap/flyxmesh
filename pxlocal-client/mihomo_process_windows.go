//go:build windows

package main

import (
	"os"
	"os/exec"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf16"
	"unsafe"

	"golang.org/x/sys/windows"
)

func startCoreProcessWithEnv(exe, home string, env []string, args ...string) (*mihomoProcess, error) {
	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return nil, err
	}
	attached := false
	defer func() {
		if !attached {
			_ = windows.CloseHandle(job)
		}
	}()
	limits := windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION{}
	limits.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
	_, err = windows.SetInformationJobObject(job, windows.JobObjectExtendedLimitInformation, uintptr(unsafe.Pointer(&limits)), uint32(unsafe.Sizeof(limits)))
	if err != nil {
		return nil, err
	}
	attrs, err := windows.NewProcThreadAttributeList(1)
	if err != nil {
		return nil, err
	}
	defer attrs.Delete()
	// PROC_THREAD_ATTRIBUTE_JOB_LIST assigns the job during CreateProcess.
	// The child cannot run outside the job, even if the parent exits at launch.
	const jobList = 0x0002000D
	jobs := [1]windows.Handle{job}
	if err := attrs.Update(jobList, unsafe.Pointer(&jobs[0]), unsafe.Sizeof(jobs)); err != nil {
		return nil, err
	}

	var startup windows.StartupInfoEx
	startup.Cb = uint32(unsafe.Sizeof(startup))
	startup.ProcThreadAttributeList = attrs.List()
	var info windows.ProcessInformation
	flags := uint32(windows.CREATE_NO_WINDOW | windows.EXTENDED_STARTUPINFO_PRESENT)
	var environment *uint16
	if len(env) != 0 {
		block, err := windowsCoreEnvironment(os.Environ(), env)
		if err != nil {
			return nil, err
		}
		flags |= windows.CREATE_UNICODE_ENVIRONMENT
		environment = &block[0]
	}
	err = windows.CreateProcess(windows.StringToUTF16Ptr(exe),
		windows.StringToUTF16Ptr(windows.ComposeCommandLine(append([]string{exe}, args...))),
		nil, nil, false, flags,
		environment, windows.StringToUTF16Ptr(home), &startup.StartupInfo, &info)
	if err != nil {
		return nil, err
	}
	attached = true
	_ = windows.CloseHandle(info.Thread)
	process := &mihomoProcess{done: make(chan struct{})}
	go func() {
		_, _ = windows.WaitForSingleObject(info.Process, windows.INFINITE)
		_ = windows.CloseHandle(info.Process)
		close(process.done)
	}()
	var closeOnce sync.Once
	process.stop = func() {
		closeOnce.Do(func() {
			_ = windows.TerminateJobObject(job, 1)
			_ = windows.CloseHandle(job)
			timer := time.NewTimer(3 * time.Second)
			defer timer.Stop()
			select {
			case <-process.done:
			case <-timer.C:
			}
		})
	}
	return process, nil
}

func hideWindow(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: windows.CREATE_NO_WINDOW}
}

// CreateProcess expects a sorted, double-NUL-terminated UTF-16 environment.
func windowsCoreEnvironment(parent, overrides []string) ([]uint16, error) {
	entries := make(map[string]string)
	for _, list := range [][]string{parent, overrides} {
		for _, entry := range list {
			if entry == "" {
				continue
			}
			// Windows has pseudo variables such as =C:=C:\path.
			key, _, _ := strings.Cut(entry[1:], "=")
			entries[strings.ToUpper(entry[:1]+key)] = entry
		}
	}
	keys := make([]string, 0, len(entries))
	for key := range entries {
		keys = append(keys, key)
	}
	slices.Sort(keys)
	var block []uint16
	for _, key := range keys {
		entry := entries[key]
		if strings.ContainsRune(entry, 0) {
			return nil, syscall.EINVAL
		}
		block = append(block, utf16.Encode([]rune(entry))...)
		block = append(block, 0)
	}
	return append(block, 0), nil
}
