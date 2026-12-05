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

// routeUnmatched labels requests that matched no registered pattern (404, and
// the 405 the mux generates for a known path with a wrong method).
const routeUnmatched = "unmatched"

// Metrics holds every collector the service exposes (SPEC-002 FR-004).
type Metrics struct {
	Registry    *prometheus.Registry
	Duration    *prometheus.HistogramVec
	Requests    *prometheus.CounterVec
	WorkCPU     prometheus.Histogram
	Calibration prometheus.Gauge
	GoMaxProcs  prometheus.Gauge
}

// NewMetrics builds a dedicated registry (no global state, so tests can create
// several instances). calibrationSource is "configured" or "thread_cpu".
func NewMetrics(version string, calibrationSource string) *Metrics {
	reg := prometheus.NewRegistry()
	m := &Metrics{
		Registry: reg,
		Duration: prometheus.NewHistogramVec(prometheus.HistogramOpts{
			Name:    "http_server_request_duration_seconds",
			Help:    "Wall-clock duration of every HTTP request handled by the server, including probes, scrapes and unmatched paths.",
			Buckets: latencyBuckets,
		}, []string{"method", "route", "code"}),
		Requests: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "http_server_requests_total",
			Help: "Every HTTP request handled by the server, including probes, scrapes and unmatched paths.",
		}, []string{"method", "route", "code"}),
		WorkCPU: prometheus.NewHistogram(prometheus.HistogramOpts{
			Name:    "incident_workload_work_cpu_seconds",
			Help:    "CPU time actually consumed by /work requests (sum over worker threads). Compare with wall-clock latency: the gap is time spent waiting, not computing. Not observed when the CPU clock could not be read.",
			Buckets: cpuBuckets,
		}),
		Calibration: prometheus.NewGauge(prometheus.GaugeOpts{
			Name:        "incident_workload_calibration_iterations_per_ms",
			Help:        "Iterations of the CPU work loop that equal 1 ms of CPU time.",
			ConstLabels: prometheus.Labels{"clock": calibrationSource},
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
		m.Duration, m.Requests, m.WorkCPU, m.Calibration, m.GoMaxProcs, buildInfo,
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

// Instrument wraps a whole http.ServeMux with RED metrics, so every request is
// counted: registered routes, probes, scrapes, 404s and mux-generated 405s.
// Labels stay bounded: route is the matched pattern's path (never the raw URL)
// or "unmatched"; method is a known HTTP method or "OTHER". Each observation
// carries a trace_id exemplar taken from a valid W3C traceparent header, or
// generated otherwise, so exemplars work before tracing exists.
func (m *Metrics) Instrument(mux http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		traceID := traceIDFrom(r)
		w.Header().Set("X-Trace-Id", traceID)
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, code: http.StatusOK}
		req := r.WithContext(withTraceID(r.Context(), traceID))
		defer func() {
			// ServeMux records the matched pattern on the request it was given.
			route := routeFromPattern(req.Pattern)
			method := boundedMethod(r.Method)
			code := strconv.Itoa(rec.code)
			m.Requests.WithLabelValues(method, route, code).Inc()
			obs := m.Duration.WithLabelValues(method, route, code)
			if eo, ok := obs.(prometheus.ExemplarObserver); ok {
				eo.ObserveWithExemplar(time.Since(start).Seconds(), prometheus.Labels{"trace_id": traceID})
			} else {
				obs.Observe(time.Since(start).Seconds())
			}
		}()
		mux.ServeHTTP(rec, req)
	})
}

// routeFromPattern turns "GET /work" into "/work"; an empty pattern (no match)
// becomes "unmatched".
func routeFromPattern(p string) string {
	if p == "" {
		return routeUnmatched
	}
	if i := strings.IndexByte(p, ' '); i >= 0 {
		p = p[i+1:]
	}
	return p
}

func boundedMethod(m string) string {
	switch m {
	case http.MethodGet, http.MethodHead, http.MethodPost, http.MethodPut, http.MethodPatch,
		http.MethodDelete, http.MethodOptions, http.MethodConnect, http.MethodTrace:
		return m
	}
	return "OTHER"
}

// traceIDFrom returns the trace id of a valid W3C traceparent header, or a
// new random id when the header is absent or invalid.
func traceIDFrom(r *http.Request) string {
	if id, ok := parseTraceparent(r.Header.Get("traceparent")); ok {
		return id
	}
	var b [16]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

// parseTraceparent validates a version-00 W3C traceparent:
// "00-<32 lowercase hex trace-id>-<16 lowercase hex parent-id>-<2 hex flags>",
// with non-zero trace and parent ids. Other versions are not supported.
func parseTraceparent(tp string) (string, bool) {
	parts := strings.Split(tp, "-")
	if len(parts) != 4 {
		return "", false
	}
	version, traceID, parentID, flags := parts[0], parts[1], parts[2], parts[3]
	if version != "00" ||
		len(traceID) != 32 || !isLowerHex(traceID) || traceID == strings.Repeat("0", 32) ||
		len(parentID) != 16 || !isLowerHex(parentID) || parentID == strings.Repeat("0", 16) ||
		len(flags) != 2 || !isLowerHex(flags) {
		return "", false
	}
	return traceID, true
}

func isLowerHex(s string) bool {
	for _, c := range s {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}
