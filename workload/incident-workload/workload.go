package main

import (
	"errors"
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
}

// NewCPUBurner returns a burner with a fixed calibration value.
func NewCPUBurner(itersPerMs uint64) (*CPUBurner, error) {
	if itersPerMs == 0 {
		return nil, errors.New("iterations per ms must be > 0")
	}
	return &CPUBurner{itersPerMs: itersPerMs}, nil
}

// IterationsPerMs returns the calibration value.
func (b *CPUBurner) IterationsPerMs() uint64 { return b.itersPerMs }

// Iterations returns the number of iterations that represent cpuMs of CPU time.
func (b *CPUBurner) Iterations(cpuMs int) uint64 {
	if cpuMs <= 0 {
		return 0
	}
	return uint64(cpuMs) * b.itersPerMs
}

// BurnResult describes one unit of work that was executed.
type BurnResult struct {
	Iterations uint64        // loop iterations actually executed (sum over workers)
	CPU        time.Duration // thread CPU time consumed; 0 when not measurable
	Checksum   uint64        // keeps the compiler from removing the loop
}

// Burn performs cpuMs of CPU work split across `parallel` goroutines.
//
// Total CPU work is independent of `parallel`: parallel=4, cpuMs=40 means
// four goroutines doing 10 ms of CPU each. Parallelism changes the *shape* of
// the demand (burstiness inside a CFS period), not its amount.
func (b *CPUBurner) Burn(cpuMs, parallel int) BurnResult {
	if parallel < 1 {
		parallel = 1
	}
	total := b.Iterations(cpuMs)
	if total == 0 {
		return BurnResult{}
	}
	per := total / uint64(parallel)
	rem := total % uint64(parallel)

	var (
		wg  sync.WaitGroup
		mu  sync.Mutex
		res BurnResult
	)
	for i := 0; i < parallel; i++ {
		n := per
		if uint64(i) < rem {
			n++
		}
		wg.Add(1)
		go func(n uint64, seed uint64) {
			defer wg.Done()
			c, s := burnOnThread(n, seed)
			mu.Lock()
			res.Iterations += n
			res.CPU += c
			res.Checksum ^= s
			mu.Unlock()
		}(n, uint64(i)+1)
	}
	wg.Wait()
	return res
}

// burnOnThread pins the goroutine to its OS thread so the thread CPU clock
// measures only this work.
func burnOnThread(n, seed uint64) (time.Duration, uint64) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	start, ok := threadCPUTime()
	s := spin(n, seed)
	if !ok {
		return 0, s
	}
	end, _ := threadCPUTime()
	return end - start, s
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

// Calibrate measures iterations per millisecond of CPU time. It runs `rounds`
// samples of `sample` iterations each and returns the median. It falls back
// to wall time when the platform cannot read thread CPU time (non-Linux dev
// machines), and reports which clock it used.
func Calibrate(sample uint64, rounds int) (itersPerMs uint64, clock string, err error) {
	if sample == 0 || rounds < 1 {
		return 0, "", errors.New("invalid calibration parameters")
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	_, cpuOK := threadCPUTime()
	clock = "thread_cpu"
	if !cpuOK {
		clock = "wall"
	}

	// Warm-up so the first sample is not penalised by frequency scaling.
	spin(sample, 1)

	results := make([]float64, 0, rounds)
	for r := 0; r < rounds; r++ {
		var elapsed time.Duration
		if cpuOK {
			start, _ := threadCPUTime()
			spin(sample, uint64(r)+1)
			end, _ := threadCPUTime()
			elapsed = end - start
		} else {
			start := time.Now()
			spin(sample, uint64(r)+1)
			elapsed = time.Since(start)
		}
		if elapsed <= 0 {
			continue
		}
		results = append(results, float64(sample)/(float64(elapsed)/float64(time.Millisecond)))
	}
	if len(results) == 0 {
		return 0, clock, errors.New("calibration produced no usable samples")
	}
	sort.Float64s(results)
	v := uint64(results[len(results)/2])
	if v == 0 {
		v = 1
	}
	return v, clock, nil
}
