package main

import (
	"errors"
	"fmt"
	"math/bits"
	"runtime"
	"sort"
	"sync"
	"time"
)

// CPUBurner performs deterministic, calibrated CPU work.
//
// The unit of work is a fixed number of iterations of an integer mixing
// function. Calibration measures iterations per millisecond of *thread CPU
// time* (not wall-clock time), so a calibration that runs while the container
// is being throttled still produces the correct value: throttling stretches
// wall time, but it does not change how many CPU cycles an iteration costs.
type CPUBurner struct {
	itersPerMs uint64
	maxMs      int
}

// NewCPUBurner returns a burner with a fixed calibration value. maxMs is the
// largest request it will accept; maxMs × itersPerMs must fit in a uint64 so
// that no accepted request can wrap around to a smaller amount of work.
func NewCPUBurner(itersPerMs uint64, maxMs int) (*CPUBurner, error) {
	if itersPerMs == 0 {
		return nil, errors.New("iterations per ms must be > 0")
	}
	if maxMs < 1 {
		return nil, errors.New("max work ms must be > 0")
	}
	if hi, _ := bits.Mul64(uint64(maxMs), itersPerMs); hi != 0 {
		return nil, fmt.Errorf("max work %d ms × %d iterations/ms overflows uint64", maxMs, itersPerMs)
	}
	return &CPUBurner{itersPerMs: itersPerMs, maxMs: maxMs}, nil
}

// IterationsPerMs returns the calibration value.
func (b *CPUBurner) IterationsPerMs() uint64 { return b.itersPerMs }

// Iterations returns the number of iterations that represent cpuMs of CPU time.
func (b *CPUBurner) Iterations(cpuMs int) (uint64, error) {
	if cpuMs < 0 || cpuMs > b.maxMs {
		return 0, fmt.Errorf("cpu ms %d outside [0, %d]", cpuMs, b.maxMs)
	}
	return uint64(cpuMs) * b.itersPerMs, nil // cannot overflow: checked in NewCPUBurner
}

// BurnResult describes one unit of work that was executed.
type BurnResult struct {
	Iterations uint64        // loop iterations executed (sum over workers)
	CPU        time.Duration // thread CPU time consumed (sum over workers)
	CPUValid   bool          // false if any worker could not read its CPU clock
	Checksum   uint64        // XOR of per-worker checksums; keeps the loop alive
}

// split returns how many iterations each of `parallel` workers runs.
func split(total uint64, parallel int) []uint64 {
	per, rem := total/uint64(parallel), total%uint64(parallel)
	out := make([]uint64, parallel)
	for i := range out {
		out[i] = per
		if uint64(i) < rem {
			out[i]++
		}
	}
	return out
}

// Burn performs cpuMs of CPU work split across `parallel` goroutines.
//
// Total CPU work is independent of `parallel`: parallel=4, cpuMs=40 means
// four goroutines doing 10 ms of CPU each. Parallelism changes the *shape* of
// the demand (burstiness inside a CFS period), not its amount.
func (b *CPUBurner) Burn(cpuMs, parallel int) (BurnResult, error) {
	if parallel < 1 {
		return BurnResult{}, fmt.Errorf("parallel must be >= 1, got %d", parallel)
	}
	total, err := b.Iterations(cpuMs)
	if err != nil {
		return BurnResult{}, err
	}
	if total == 0 {
		return BurnResult{CPUValid: true}, nil
	}

	var (
		wg  sync.WaitGroup
		mu  sync.Mutex
		res = BurnResult{CPUValid: true}
	)
	for i, n := range split(total, parallel) {
		wg.Add(1)
		go func(n, seed uint64) {
			defer wg.Done()
			c, s, cerr := burnOnThread(n, seed)
			mu.Lock()
			res.Iterations += n
			res.Checksum ^= s
			if cerr != nil {
				res.CPUValid = false
			} else {
				res.CPU += c
			}
			mu.Unlock()
		}(n, uint64(i)+1)
	}
	wg.Wait()
	if !res.CPUValid {
		res.CPU = 0
	}
	return res, nil
}

// cpuClock reads the calling thread's CPU time. Tests replace it to exercise
// clock failures.
var cpuClock = threadCPUTime

// burnOnThread pins the goroutine to its OS thread so the thread CPU clock
// measures only this work. The checksum is always returned; the CPU time is
// valid only when both clock reads succeed.
func burnOnThread(n, seed uint64) (time.Duration, uint64, error) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	start, err1 := cpuClock()
	s := spin(n, seed)
	end, err2 := cpuClock()
	if err := errors.Join(err1, err2); err != nil {
		return 0, s, err
	}
	return end - start, s, nil
}

// spin is the deterministic unit of work: an xorshift64* mixer. It touches no
// memory beyond registers, so its cost does not depend on cache state or
// memory limits.
//
//go:noinline
func spin(n, x uint64) uint64 {
	if x == 0 {
		x = 0x9E3779B97F4A7C15
	}
	for i := uint64(0); i < n; i++ {
		x ^= x >> 12
		x ^= x << 25
		x ^= x >> 27
		x *= 0x2545F4914F6CDD1D
	}
	return x
}

// Calibrate measures iterations per millisecond of thread CPU time. It runs
// `rounds` samples of `sample` iterations each and returns the median. It
// fails if the thread CPU clock cannot be read: there is deliberately no
// wall-clock fallback (SPEC-002 FR-002).
func Calibrate(sample uint64, rounds int) (uint64, error) {
	if sample == 0 || rounds < 1 {
		return 0, errors.New("invalid calibration parameters")
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	if _, err := cpuClock(); err != nil {
		return 0, fmt.Errorf("thread CPU clock unavailable: %w", err)
	}
	// Warm-up so the first sample is not penalised by frequency scaling.
	spin(sample, 1)

	results := make([]float64, 0, rounds)
	for r := 0; r < rounds; r++ {
		start, err1 := cpuClock()
		spin(sample, uint64(r)+1)
		end, err2 := cpuClock()
		if err := errors.Join(err1, err2); err != nil {
			return 0, fmt.Errorf("thread CPU clock read failed in round %d: %w", r, err)
		}
		elapsed := end - start
		if elapsed <= 0 {
			continue
		}
		results = append(results, float64(sample)/(float64(elapsed)/float64(time.Millisecond)))
	}
	if len(results) == 0 {
		return 0, errors.New("calibration produced no usable samples")
	}
	sort.Float64s(results)
	v := uint64(results[len(results)/2])
	if v == 0 {
		v = 1
	}
	return v, nil
}
