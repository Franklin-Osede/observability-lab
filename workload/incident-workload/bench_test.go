package main

import (
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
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
	iters, _, err := Calibrate(2_000_000, 5)
	if err != nil {
		b.Fatal(err)
	}
	burner, _ := NewCPUBurner(iters)
	for _, p := range []int{1, 2, 4} {
		b.Run("parallel="+string(rune('0'+p)), func(b *testing.B) {
			for b.Loop() {
				burner.Burn(10, p)
			}
		})
	}
}

// BenchmarkWorkHandlerOverhead measures the HTTP + instrumentation overhead of
// /work with zero CPU work requested.
func BenchmarkWorkHandlerOverhead(b *testing.B) {
	cfg, _ := loadConfig(func(string) string { return "" })
	cfg.ItersPerMs = 1_000
	s, err := newServer(cfg, slog.New(slog.NewTextHandler(io.Discard, nil)))
	if err != nil {
		b.Fatal(err)
	}
	h := s.routes()
	req := httptest.NewRequest(http.MethodGet, "/work?ms=0", nil)
	for b.Loop() {
		h.ServeHTTP(httptest.NewRecorder(), req)
	}
}
