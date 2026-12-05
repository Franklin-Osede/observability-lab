package main

import (
	"crypto/rand"
	"encoding/hex"
	"net/http"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/collectors"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

// latencyBuckets are fine-grained between 50 ms and 5 s, where CPU throttling
// shows up (CFS period is 100 ms), with a few buckets below for the healthy
// baseline and above for saturation.
var latencyBuckets = []float64{
	0.005, 0.01, 0.025,
	0.05, 0.075, 0.1, 0.125, 0.15, 0.2, 0.25, 0.3, 0.4, 0.5, 0.75,
	1, 1.5, 2, 3, 4, 5,
	7.5, 10,
}

// cpuBuckets describe CPU time actually consumed by a request.
var cpuBuckets = []float64{0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5}

// Metrics holds every collector the service exposes.
type Metrics struct {
	Registry      *prometheus.Registry
	Duration      *prometheus.HistogramVec
	Requests      *prometheus.CounterVec
	InFlight      prometheus.Gauge
	WorkCPU       prometheus.Histogram
	WorkRequested prometheus.Histogram
	Calibration   prometheus.Gauge
	GoMaxProcs    prometheus.Gauge
}

// NewMetrics builds a dedicated registry (no global state, so tests can create
// several instances).
func NewMetrics(version string, calibrationClock string) *Metrics {
	reg := prometheus.NewRegistry()
	m := &Metrics{
		Registry: reg,
		Duration: prometheus.NewHistogramVec(prometheus.HistogramOpts{
			Name:    "http_server_request_duration_seconds",
			Help:    "Wall-clock duration of HTTP requests handled by the server.",
			Buckets: latencyBuckets,
		}, []string{"method", "route", "code"}),
		Requests: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "http_server_requests_total",
			Help: "HTTP requests handled by the server.",
		}, []string{"method", "route", "code"}),
		InFlight: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "http_server_requests_in_flight",
			Help: "Requests currently being served.",
		}),
		WorkCPU: prometheus.NewHistogram(prometheus.HistogramOpts{
			Name:    "incident_workload_work_cpu_seconds",
			Help:    "CPU time actually consumed by /work requests (sum over worker threads). Compare with wall-clock latency: the gap is time spent waiting, not computing.",
			Buckets: cpuBuckets,
		}),
		WorkRequested: prometheus.NewHistogram(prometheus.HistogramOpts{
			Name:    "incident_workload_work_requested_cpu_seconds",
			Help:    "CPU time requested by /work callers (the ms parameter).",
			Buckets: cpuBuckets,
		}),
		Calibration: prometheus.NewGauge(prometheus.GaugeOpts{
			Name:        "incident_workload_calibration_iterations_per_ms",
			Help:        "Iterations of the CPU work loop that equal 1 ms of CPU time.",
			ConstLabels: prometheus.Labels{"clock": calibrationClock},
		}),
		GoMaxProcs: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "incident_workload_gomaxprocs",
			Help: "GOMAXPROCS seen by the Go runtime (Go >= 1.25 derives it from the cgroup CPU limit).",
		}),
	}
	buildInfo := prometheus.NewGaugeVec(prometheus.GaugeOpts{
		Name: "incident_workload_build_info",
		Help: "Build information.",
	}, []string{"version", "goversion"})
	buildInfo.WithLabelValues(version, runtime.Version()).Set(1)

	reg.MustRegister(
		m.Duration, m.Requests, m.InFlight, m.WorkCPU, m.WorkRequested, m.Calibration, m.GoMaxProcs, buildInfo,
		collectors.NewGoCollector(),
		collectors.NewProcessCollector(collectors.ProcessCollectorOpts{}),
	)
	m.GoMaxProcs.Set(float64(runtime.GOMAXPROCS(0)))
	return m
}

// Handler exposes metrics in OpenMetrics format, which is required for
// Prometheus to ingest exemplars.
func (m *Metrics) Handler() http.Handler {
	return promhttp.HandlerFor(m.Registry, promhttp.HandlerOpts{EnableOpenMetrics: true})
}

// statusRecorder captures the response code.
type statusRecorder struct {
	http.ResponseWriter
	code int
}

func (r *statusRecorder) WriteHeader(code int) {
	r.code = code
	r.ResponseWriter.WriteHeader(code)
}

// Instrument wraps a handler with RED metrics. route must be a fixed label
// value (never the raw URL) to keep cardinality bounded. Each observation
// carries a trace_id exemplar: taken from an incoming W3C traceparent header
// when present, generated otherwise, so exemplars work before tracing exists.
func (m *Metrics) Instrument(route string, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		traceID := traceIDFrom(r)
		w.Header().Set("X-Trace-Id", traceID)
		m.InFlight.Inc()
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, code: http.StatusOK}
		defer func() {
			m.InFlight.Dec()
			code := strconv.Itoa(rec.code)
			m.Requests.WithLabelValues(r.Method, route, code).Inc()
			obs := m.Duration.WithLabelValues(r.Method, route, code)
			if eo, ok := obs.(prometheus.ExemplarObserver); ok {
				eo.ObserveWithExemplar(time.Since(start).Seconds(), prometheus.Labels{"trace_id": traceID})
			} else {
				obs.Observe(time.Since(start).Seconds())
			}
		}()
		next.ServeHTTP(rec, r.WithContext(withTraceID(r.Context(), traceID)))
	})
}

// traceIDFrom extracts the trace id from a W3C traceparent header
// ("00-<32 hex>-<16 hex>-<2 hex>") or generates a new random one.
func traceIDFrom(r *http.Request) string {
	if tp := r.Header.Get("traceparent"); tp != "" {
		parts := strings.Split(tp, "-")
		if len(parts) == 4 && len(parts[1]) == 32 && isHex(parts[1]) && parts[1] != strings.Repeat("0", 32) {
			return parts[1]
		}
	}
	var b [16]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

func isHex(s string) bool {
	for _, c := range s {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}
