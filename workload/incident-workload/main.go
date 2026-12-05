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
	"net"
	"net/http"
	"net/url"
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

// routes returns the instrumented handler: every request, matched or not, goes
// through the RED metrics middleware.
func (s *Server) routes() http.Handler { return s.metrics.Instrument(s.mux()) }

// mux returns the bare router, without instrumentation (used directly only by
// the overhead benchmark's control case).
func (s *Server) mux() *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /work", s.handleWork)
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
	q, err := url.ParseQuery(r.URL.RawQuery)
	if err != nil {
		http.Error(w, "malformed query string", http.StatusBadRequest)
		return
	}
	ms, err := intParam(q, "ms", 0, 0, s.cfg.MaxWorkMs)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	parallel, err := intParam(q, "parallel", 1, 1, s.cfg.MaxParallel)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	start := time.Now()
	res, err := s.burner.Burn(ms, parallel)
	wall := time.Since(start)
	if err != nil { // unreachable after validation; never report success for wrong work
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	cpuMs := -1.0
	if res.CPUValid {
		cpuMs = float64(res.CPU) / float64(time.Millisecond)
		s.metrics.WorkCPU.Observe(res.CPU.Seconds())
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

// intParam reads an optional integer query parameter. Omitted means the
// default; present but empty, repeated, non-numeric or out of range is an
// error, so a malformed request never silently becomes a default request.
func intParam(q url.Values, key string, def, lo, hi int) (int, error) {
	vals, present := q[key]
	if !present {
		return def, nil
	}
	if len(vals) != 1 {
		return 0, fmt.Errorf("%s must be given at most once", key)
	}
	if vals[0] == "" {
		return 0, fmt.Errorf("%s must not be empty", key)
	}
	n, err := strconv.Atoi(vals[0])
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
		iters, err = Calibrate(10_000_000, 7)
		if err != nil {
			return nil, fmt.Errorf("calibration: %w", err)
		}
		clock = "thread_cpu"
	}
	burner, err := NewCPUBurner(iters, cfg.MaxWorkMs)
	if err != nil {
		return nil, err
	}
	m := NewMetrics(version, clock)
	m.Calibration.Set(float64(iters))
	log.Info("calibrated", "iterations_per_ms", iters, "clock", clock,
		"gomaxprocs", runtime.GOMAXPROCS(0), "numcpu", runtime.NumCPU())
	return &Server{cfg: cfg, burner: burner, metrics: m, log: log}, nil
}

// serve runs h on ln until ctx is cancelled, then drops readiness and shuts
// down gracefully: new connections are refused, in-flight requests may finish
// within cfg.ShutdownTimeout. It returns an error if the deadline is exceeded.
func (s *Server) serve(ctx context.Context, ln net.Listener, h http.Handler) error {
	httpSrv := &http.Server{Handler: h, ReadHeaderTimeout: 5 * time.Second}
	errCh := make(chan error, 1)
	go func() { errCh <- httpSrv.Serve(ln) }()
	s.ready.Store(true)
	s.log.Info("listening", "addr", ln.Addr().String())

	select {
	case err := <-errCh:
		s.ready.Store(false)
		if errors.Is(err, http.ErrServerClosed) {
			return nil
		}
		return err
	case <-ctx.Done():
	}
	s.ready.Store(false)
	s.log.Info("shutting down", "timeout", s.cfg.ShutdownTimeout.String())
	shutCtx, cancel := context.WithTimeout(context.Background(), s.cfg.ShutdownTimeout)
	defer cancel()
	if err := httpSrv.Shutdown(shutCtx); err != nil {
		return fmt.Errorf("graceful shutdown: %w", err)
	}
	s.log.Info("shutdown complete")
	return nil
}

func main() {
	log := slog.New(slog.NewJSONHandler(os.Stdout, nil)).With("service", "incident-workload", "version", version)

	if len(os.Args) > 1 && os.Args[1] == "calibrate" {
		iters, err := Calibrate(10_000_000, 15)
		if err != nil {
			log.Error("calibration failed", "err", err)
			os.Exit(1)
		}
		fmt.Printf("WORK_ITERATIONS_PER_MS=%d  # clock=thread_cpu gomaxprocs=%d\n", iters, runtime.GOMAXPROCS(0))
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
	ln, err := net.Listen("tcp", cfg.Addr)
	if err != nil {
		log.Error("listen failed", "err", err)
		os.Exit(1)
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	if err := srv.serve(ctx, ln, srv.routes()); err != nil {
		log.Error("server stopped with error", "err", err)
		os.Exit(1)
	}
}
