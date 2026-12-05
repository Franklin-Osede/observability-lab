//go:build linux || darwin

package main

import (
	"time"

	"golang.org/x/sys/unix"
)

// threadCPUTime returns the CPU time consumed by the calling OS thread, read
// from CLOCK_THREAD_CPUTIME_ID (nanosecond precision, unlike getrusage, whose
// values can be tick-based). Callers must hold runtime.LockOSThread.
func threadCPUTime() (time.Duration, error) {
	var ts unix.Timespec
	if err := unix.ClockGettime(unix.CLOCK_THREAD_CPUTIME_ID, &ts); err != nil {
		return 0, err
	}
	return time.Duration(ts.Nano()), nil
}
