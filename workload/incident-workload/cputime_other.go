//go:build !linux && !darwin

package main

import (
	"errors"
	"time"
)

// errNoThreadCPUClock is returned where CLOCK_THREAD_CPUTIME_ID is unavailable.
// There is no wall-clock fallback: calibrating against wall time would make the
// amount of work depend on scheduling delays (SPEC-002 FR-002).
var errNoThreadCPUClock = errors.New("thread CPU clock not supported on this platform")

func threadCPUTime() (time.Duration, error) { return 0, errNoThreadCPUClock }
