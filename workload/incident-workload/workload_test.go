package main

import (
	"errors"
	"math"
	"sync/atomic"
	"testing"
	"time"
)

func TestSpinIsDeterministic(t *testing.T) {
	if spin(10_000, 42) != spin(10_000, 42) {
		t.Fatal("spin must return the same checksum for the same input")
	}
	if spin(10_000, 42) == spin(10_001, 42) {
		t.Fatal("spin checksum should depend on the iteration count")
	}
}

func TestNewCPUBurner(t *testing.T) {
	cases := []struct {
		name  string
		iters uint64
		maxMs int
		ok    bool
	}{
		{"zero calibration", 0, 2000, false},
		{"zero max", 1000, 0, false},
		{"negative max", 1000, -1, false},
		{"product just fits", math.MaxUint64 / 2000, 2000, true},
		{"product overflows by one", math.MaxUint64/2000 + 1, 2000, false},
		{"reviewer case 2^63 × 2", 1 << 63, 2, false},
		{"typical", 400_000, 2000, true},
	}
	for _, tc := range cases {
		_, err := NewCPUBurner(tc.iters, tc.maxMs)
		if (err == nil) != tc.ok {
			t.Errorf("%s: NewCPUBurner(%d, %d) err=%v, want ok=%v", tc.name, tc.iters, tc.maxMs, err, tc.ok)
		}
	}
}

func TestIterations(t *testing.T) {
	b, err := NewCPUBurner(1000, 50)
	if err != nil {
		t.Fatal(err)
	}
	for ms, want := range map[int]uint64{0: 0, 1: 1000, 25: 25_000, 50: 50_000} {
		got, err := b.Iterations(ms)
		if err != nil || got != want {
			t.Errorf("Iterations(%d) = %d, %v; want %d", ms, got, err, want)
		}
	}
	for _, ms := range []int{-1, 51} {
		if _, err := b.Iterations(ms); err == nil {
			t.Errorf("Iterations(%d): expected out-of-range error", ms)
		}
	}
}

// expectedChecksum recomputes, independently of Burn and split, what Burn must
// return: worker i (seed i+1) runs total/p iterations, plus one for the first
// total%p workers, and the results are XORed. Because spin's output depends on
// the exact iteration count, a matching checksum proves the loops actually ran
// the assigned work, not just that the accounting adds up.
func expectedChecksum(total uint64, p int) uint64 {
	var x uint64
	for i := 0; i < p; i++ {
		n := total / uint64(p)
		if uint64(i) < total%uint64(p) {
			n++
		}
		x ^= spin(n, uint64(i)+1)
	}
	return x
}

func TestBurnExecutesExactWork(t *testing.T) {
	b, _ := NewCPUBurner(1_000, 100)
	for _, tc := range []struct{ ms, parallel int }{{1, 1}, {7, 3}, {10, 4}, {3, 8}, {1, 7}} {
		res, err := b.Burn(tc.ms, tc.parallel)
		if err != nil {
			t.Fatal(err)
		}
		total := uint64(tc.ms) * 1_000
		if res.Iterations != total {
			t.Errorf("Burn(%d, %d): iterations %d, want %d", tc.ms, tc.parallel, res.Iterations, total)
		}
		if want := expectedChecksum(total, tc.parallel); res.Checksum != want {
			t.Errorf("Burn(%d, %d): checksum %x, want %x (work not executed as assigned)", tc.ms, tc.parallel, res.Checksum, want)
		}
		if res.Checksum == expectedChecksum(total-1, tc.parallel) {
			t.Errorf("Burn(%d, %d): checksum cannot tell %d from %d iterations", tc.ms, tc.parallel, total, total-1)
		}
	}
}

func TestBurnZeroWork(t *testing.T) {
	b, _ := NewCPUBurner(1_000, 10)
	res, err := b.Burn(0, 4)
	if err != nil || res.Iterations != 0 || !res.CPUValid || res.CPU != 0 {
		t.Fatalf("Burn(0, 4) = %+v, %v", res, err)
	}
}

func TestBurnRejectsInvalidInput(t *testing.T) {
	b, _ := NewCPUBurner(1_000, 10)
	for _, tc := range []struct{ ms, parallel int }{{11, 1}, {-1, 1}, {1, 0}, {1, -2}} {
		if _, err := b.Burn(tc.ms, tc.parallel); err == nil {
			t.Errorf("Burn(%d, %d): expected error", tc.ms, tc.parallel)
		}
	}
}

// withClock replaces the CPU clock for one test.
func withClock(t *testing.T, c func() (time.Duration, error)) {
	t.Helper()
	orig := cpuClock
	cpuClock = c
	t.Cleanup(func() { cpuClock = orig })
}

// failAfter returns a clock that succeeds n times, then fails.
func failAfter(n int) func() (time.Duration, error) {
	var calls atomic.Int64 // Burn reads the clock from several goroutines
	return func() (time.Duration, error) {
		c := calls.Add(1)
		if c > int64(n) {
			return 0, errors.New("clock read failed")
		}
		return time.Duration(c) * time.Millisecond, nil
	}
}

func TestBurnInvalidatesCPUWhenAnyClockReadFails(t *testing.T) {
	b, _ := NewCPUBurner(1_000, 10)
	for _, okReads := range []int{0, 1, 3} { // fail on start, on end, on a later worker
		withClock(t, failAfter(okReads))
		res, err := b.Burn(4, 2)
		if err != nil {
			t.Fatal(err)
		}
		if res.CPUValid || res.CPU != 0 {
			t.Errorf("okReads=%d: CPU must be invalid and zero, got valid=%v cpu=%v", okReads, res.CPUValid, res.CPU)
		}
		if res.Iterations != 4_000 || res.Checksum != expectedChecksum(4_000, 2) {
			t.Errorf("okReads=%d: work must still run in full", okReads)
		}
	}
}

func TestCalibrateRejectsInvalidInput(t *testing.T) {
	if _, err := Calibrate(0, 3); err == nil {
		t.Fatal("expected error for zero sample")
	}
	if _, err := Calibrate(1000, 0); err == nil {
		t.Fatal("expected error for zero rounds")
	}
}

// Calibration must fail, never fall back to wall time, when the thread CPU
// clock is unavailable or any sample read fails (SPEC-002 FR-002).
func TestCalibrateFailsWithoutThreadCPUClock(t *testing.T) {
	for _, okReads := range []int{0, 1, 2, 4} {
		withClock(t, failAfter(okReads))
		if v, err := Calibrate(1000, 3); err == nil {
			t.Errorf("okReads=%d: expected error, got %d iterations/ms", okReads, v)
		}
	}
}

func TestCalibrateUsesCPUClock(t *testing.T) {
	// A fake clock that advances exactly 2 ms per read: each sample spans one
	// read pair, so 1000 iterations / 2 ms = 500 iterations/ms, whatever the
	// wall time.
	var now time.Duration
	withClock(t, func() (time.Duration, error) { now += 2 * time.Millisecond; return now, nil })
	v, err := Calibrate(1000, 5)
	if err != nil || v != 500 {
		t.Fatalf("Calibrate = %d, %v; want 500", v, err)
	}
}
