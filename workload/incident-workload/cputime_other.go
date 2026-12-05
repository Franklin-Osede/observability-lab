//go:build !linux

package main

import "time"

// threadCPUTime is unavailable outside Linux; calibration falls back to wall
// time and per-request CPU time is reported as unknown.
func threadCPUTime() (time.Duration, bool) { return 0, false }
