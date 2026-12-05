//go:build integration

package main

import (
	"runtime"
	"testing"
	"time"
)

// TestBurnConsumesRequestedCPU checks the calibration contract against the
// real CPU clock: requesting N ms must consume ~N ms of thread CPU time,
// however the work is split. It is timing-dependent, so it is excluded from
// the unit suite and runs with `make test-integration`.
func TestBurnConsumesRequestedCPU(t *testing.T) {
	if runtime.GOOS != "linux" && runtime.GOOS != "darwin" {
		t.Skip("thread CPU time is only measurable on Linux and macOS")
	}
	iters, err := Calibrate(2_000_000, 9)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := NewCPUBurner(iters, 50)
	for _, parallel := range []int{1, 2, 4} {
		const ms = 50
		res, err := b.Burn(ms, parallel)
		if err != nil || !res.CPUValid {
			t.Fatalf("parallel=%d: burn failed or CPU unmeasurable: %v", parallel, err)
		}
		got := float64(res.CPU) / float64(time.Millisecond)
		// ±25%: shared machines are noisy, calibration is ~±10%.
		if got < ms*0.75 || got > ms*1.25 {
			t.Errorf("parallel=%d: requested %d ms CPU, measured %.1f ms", parallel, ms, got)
		}
		t.Logf("parallel=%d requested=%dms measured_cpu=%.1fms", parallel, ms, got)
	}
}
