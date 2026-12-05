//go:build windows

package main

import (
	"sync"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

func startCoreProcess(exe, home string, args ...string) (*mihomoProcess, error) {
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
	err = windows.CreateProcess(windows.StringToUTF16Ptr(exe),
		windows.StringToUTF16Ptr(windows.ComposeCommandLine(append([]string{exe}, args...))),
		nil, nil, false, windows.CREATE_NO_WINDOW|windows.EXTENDED_STARTUPINFO_PRESENT,
		nil, windows.StringToUTF16Ptr(home), &startup.StartupInfo, &info)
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
