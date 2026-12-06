package main

// Each child signals completion after it has been reaped. stop must release
// the process and its listeners before the next engine starts.
type mihomoProcess struct {
	done chan struct{}
	stop func()
}

func startCoreProcess(exe, home string, args ...string) (*mihomoProcess, error) {
	return startCoreProcessWithEnv(exe, home, nil, args...)
}
