package main

import (
	"net/http"
	"net/http/httptest"
	"strconv"
	"testing"
)

// BenchmarkSpin reports ns per loop iteration; its inverse (x1e6) is a rough
// cross-check of WORK_ITERATIONS_PER_MS on the machine running it.
func BenchmarkSpin(b *testing.B) {
	var sink uint64
	for b.Loop() {
		sink ^= spin(1, sink)
	}
	_ = sink
}

func BenchmarkBurn10ms(b *testing.B) {
	iters, err := Calibrate(2_000_000, 5)
	if err != nil {
		b.Fatal(err)
	}
	burner, _ := NewCPUBurner(iters, 10)
	for _, p := range []int{1, 2, 4} {
		b.Run("parallel="+strconv.Itoa(p), func(b *testing.B) {
			for b.Loop() {
				if _, err := burner.Burn(10, p); err != nil {
					b.Fatal(err)
				}
			}
		})
	}
}

// BenchmarkWorkHandler compares /work served through the bare mux (control)
// with the same mux wrapped by the metrics middleware. The difference between
// the two is the instrumentation overhead per request. ms=0 isolates the
// overhead; ms=1 shows it next to the smallest real request.
func BenchmarkWorkHandler(b *testing.B) {
	cfg, _ := loadConfig(func(string) string { return "" })
	iters, err := Calibrate(2_000_000, 5)
	if err != nil {
		b.Fatal(err)
	}
	cfg.ItersPerMs = iters
	s, err := newServer(cfg, quietLog())
	if err != nil {
		b.Fatal(err)
	}
	handlers := []struct {
		name string
		h    http.Handler
	}{{"control", s.mux()}, {"instrumented", s.routes()}}
	for _, ms := range []string{"0", "1"} {
		for _, hc := range handlers {
			b.Run("ms="+ms+"/"+hc.name, func(b *testing.B) {
				req := httptest.NewRequest(http.MethodGet, "/work?ms="+ms, nil)
				for b.Loop() {
					hc.h.ServeHTTP(httptest.NewRecorder(), req)
				}
			})
		}
	}
}
