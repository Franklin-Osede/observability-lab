// Command incident-workload is a small HTTP service built to be broken on
// purpose. It exposes deterministic, calibrated CPU work and the telemetry
// needed to diagnose what happens to it under resource pressure.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"runtime"
	"strconv"
	"sync/atomic"
	"syscall"
	"time"
)

var version = "dev" // overridden with -ldflags "-X main.version=..."

type ctxKey struct{}

func withTraceID(ctx context.Context, id string) context.Context {
	return context.WithValue(ctx, ctxKey{}, id)
}

func traceIDFromContext(ctx context.Context) string {
	id, _ := ctx.Value(ctxKey{}).(string)
	return id
}

// Config is read from environment variables.
type Config struct {
	Addr            string
	MaxWorkMs       int
	MaxParallel     int
	ItersPerMs      uint64 // 0 means auto-calibrate at startup
	LogRequests     bool
	ShutdownTimeout time.Duration
}

func loadConfig(getenv func(string) string) (Config, error) {
	c := Config{
		Addr:            ":8080",
		MaxWorkMs:       2000,
		MaxParallel:     8,
		ShutdownTimeout: 10 * time.Second,
	}
	if v := getenv("LISTEN_ADDR"); v != "" {
		c.Addr = v
	}
	var err error
	if c.MaxWorkMs, err = intEnv(getenv, "WORK_MAX_MS", c.MaxWorkMs); err != nil {
		return c, err
	}
	if c.MaxParallel, err = intEnv(getenv, "WORK_MAX_PARALLEL", c.MaxParallel); err != nil {
		return c, err
	}
	if v := getenv("WORK_ITERATIONS_PER_MS"); v != "" {
		n, perr := strconv.ParseUint(v, 10, 64)
		if perr != nil || n == 0 {
			return c, fmt.Errorf("WORK_ITERATIONS_PER_MS must be a positive integer, got %q", v)
		}
		c.ItersPerMs = n
	}
	c.LogRequests = getenv("LOG_REQUESTS") == "true"
	return c, nil
}

func intEnv(getenv func(string) string, key string, def int) (int, error) {
	v := getenv(key)
	if v == "" {
		return def, nil
	}
	n, err := strconv.Atoi(v)
	if err != nil || n <= 0 {
		return 0, fmt.Errorf("%s must be a positive integer, got %q", key, v)
	}
	return n, nil
}

// Server wires handlers, metrics and the CPU burner.
type Server struct {
	cfg     Config
	burner  *CPUBurner
	metrics *Metrics
	log     *slog.Logger
	ready   atomic.Bool
}

func (s *Server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.Handle("GET /work", s.metrics.Instrument("/work", http.HandlerFunc(s.handleWork)))
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok\n"))
	})
	mux.HandleFunc("GET /readyz", func(w http.ResponseWriter, _ *http.Request) {
		if !s.ready.Load() {
			http.Error(w, "not ready", http.StatusServiceUnavailable)
			return
		}
		_, _ = w.Write([]byte("ready\n"))
	})
	mux.Handle("GET /metrics", s.metrics.Handler())
	return mux
}

type workResponse struct {
	RequestedCPUMs int     `json:"requested_cpu_ms"`
	Parallel       int     `json:"parallel"`
	Iterations     uint64  `json:"iterations"`
	CPUMs          float64 `json:"cpu_ms"`  // measured thread CPU time, -1 if unknown
	WallMs         float64 `json:"wall_ms"` // time spent in the handler
	Checksum       string  `json:"checksum"`
	TraceID        string  `json:"trace_id"`
}

// handleWork burns ?ms= milliseconds of CPU time split across ?parallel=
// goroutines (default 1).
func (s *Server) handleWork(w http.ResponseWriter, r *http.Request) {
	ms, err := queryInt(r, "ms", 0, 0, s.cfg.MaxWorkMs)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	parallel, err := queryInt(r, "parallel", 1, 1, s.cfg.MaxParallel)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	start := time.Now()
	res := s.burner.Burn(ms, parallel)
	wall := time.Since(start)
	cpu := res.CPU

	s.metrics.WorkRequested.Observe(float64(ms) / 1000)
	cpuMs := -1.0
	if cpu > 0 || ms == 0 {
		cpuMs = float64(cpu) / float64(time.Millisecond)
		s.metrics.WorkCPU.Observe(cpu.Seconds())
	}
	resp := workResponse{
		RequestedCPUMs: ms,
		Parallel:       parallel,
		Iterations:     res.Iterations,
		CPUMs:          cpuMs,
		WallMs:         float64(wall) / float64(time.Millisecond),
		Checksum:       strconv.FormatUint(res.Checksum, 16),
		TraceID:        traceIDFromContext(r.Context()),
	}
	if s.cfg.LogRequests {
		s.log.Info("work", "trace_id", resp.TraceID, "ms", ms, "parallel", parallel,
			"cpu_ms", resp.CPUMs, "wall_ms", resp.WallMs)
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(resp)
}

func queryInt(r *http.Request, key string, def, lo, hi int) (int, error) {
	v := r.URL.Query().Get(key)
	if v == "" {
		return def, nil
	}
	n, err := strconv.Atoi(v)
	if err != nil {
		return 0, fmt.Errorf("%s must be an integer", key)
	}
	if n < lo || n > hi {
		return 0, fmt.Errorf("%s must be between %d and %d", key, lo, hi)
	}
	return n, nil
}

func newServer(cfg Config, log *slog.Logger) (*Server, error) {
	iters, clock := cfg.ItersPerMs, "configured"
	if iters == 0 {
		var err error
		iters, clock, err = Calibrate(10_000_000, 7)
		if err != nil {
			return nil, fmt.Errorf("calibration: %w", err)
		}
	}
	burner, err := NewCPUBurner(iters)
	if err != nil {
		return nil, err
	}
	m := NewMetrics(version, clock)
	m.Calibration.Set(float64(iters))
	log.Info("calibrated", "iterations_per_ms", iters, "clock", clock,
		"gomaxprocs", runtime.GOMAXPROCS(0), "numcpu", runtime.NumCPU())
	return &Server{cfg: cfg, burner: burner, metrics: m, log: log}, nil
}

func main() {
	log := slog.New(slog.NewJSONHandler(os.Stdout, nil)).With("service", "incident-workload", "version", version)

	if len(os.Args) > 1 && os.Args[1] == "calibrate" {
		iters, clock, err := Calibrate(10_000_000, 15)
		if err != nil {
			log.Error("calibration failed", "err", err)
			os.Exit(1)
		}
		fmt.Printf("WORK_ITERATIONS_PER_MS=%d  # clock=%s gomaxprocs=%d\n", iters, clock, runtime.GOMAXPROCS(0))
		return
	}

	cfg, err := loadConfig(os.Getenv)
	if err != nil {
		log.Error("invalid configuration", "err", err)
		os.Exit(2)
	}
	srv, err := newServer(cfg, log)
	if err != nil {
		log.Error("startup failed", "err", err)
		os.Exit(1)
	}

	httpSrv := &http.Server{
		Addr:              cfg.Addr,
		Handler:           srv.routes(),
		ReadHeaderTimeout: 5 * time.Second,
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	errCh := make(chan error, 1)
	go func() {
		log.Info("listening", "addr", cfg.Addr)
		errCh <- httpSrv.ListenAndServe()
	}()
	srv.ready.Store(true)

	select {
	case err := <-errCh:
		if err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Error("server failed", "err", err)
			os.Exit(1)
		}
	case <-ctx.Done():
		srv.ready.Store(false)
		log.Info("shutting down")
		shutCtx, cancel := context.WithTimeout(context.Background(), cfg.ShutdownTimeout)
		defer cancel()
		if err := httpSrv.Shutdown(shutCtx); err != nil {
			log.Error("graceful shutdown failed", "err", err)
		}
	}
}
