package main

import (
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	dto "github.com/prometheus/client_model/go"
)

func TestSpinIsDeterministic(t *testing.T) {
	if spin(10_000, 42) != spin(10_000, 42) {
		t.Fatal("spin must return the same checksum for the same input")
	}
	if spin(10_000, 42) == spin(10_001, 42) {
		t.Fatal("spin checksum should depend on the iteration count")
	}
}

func TestIterationsScaleLinearly(t *testing.T) {
	b, err := NewCPUBurner(1000)
	if err != nil {
		t.Fatal(err)
	}
	cases := map[int]uint64{0: 0, -5: 0, 1: 1000, 25: 25_000}
	for ms, want := range cases {
		if got := b.Iterations(ms); got != want {
			t.Errorf("Iterations(%d) = %d, want %d", ms, got, want)
		}
	}
}

func TestNewCPUBurnerRejectsZero(t *testing.T) {
	if _, err := NewCPUBurner(0); err == nil {
		t.Fatal("expected error for zero calibration")
	}
}

// TestBurnExecutesExactIterations checks the amount of work, not its duration:
// the number of iterations depends only on ms and the calibration value, and
// splitting across goroutines never loses or duplicates work.
func TestBurnExecutesExactIterations(t *testing.T) {
	b, _ := NewCPUBurner(1_000)
	for _, tc := range []struct{ ms, parallel int }{{0, 1}, {1, 1}, {7, 3}, {10, 4}, {3, 8}} {
		res := b.Burn(tc.ms, tc.parallel)
		if want := uint64(tc.ms) * 1_000; res.Iterations != want {
			t.Errorf("Burn(%d, %d) executed %d iterations, want %d", tc.ms, tc.parallel, res.Iterations, want)
		}
	}
}

func TestBurnChecksumIsDeterministic(t *testing.T) {
	b, _ := NewCPUBurner(1_000)
	if b.Burn(5, 2).Checksum != b.Burn(5, 2).Checksum {
		t.Fatal("same work must produce the same checksum")
	}
}

func TestCalibrateRejectsInvalidInput(t *testing.T) {
	if _, _, err := Calibrate(0, 3); err == nil {
		t.Fatal("expected error for zero sample")
	}
	if _, _, err := Calibrate(1000, 0); err == nil {
		t.Fatal("expected error for zero rounds")
	}
}

func TestLoadConfig(t *testing.T) {
	env := map[string]string{"WORK_ITERATIONS_PER_MS": "123", "WORK_MAX_MS": "500", "LOG_REQUESTS": "true"}
	c, err := loadConfig(func(k string) string { return env[k] })
	if err != nil {
		t.Fatal(err)
	}
	if c.ItersPerMs != 123 || c.MaxWorkMs != 500 || !c.LogRequests || c.Addr != ":8080" {
		t.Fatalf("unexpected config: %+v", c)
	}
	for _, bad := range []map[string]string{
		{"WORK_ITERATIONS_PER_MS": "0"},
		{"WORK_ITERATIONS_PER_MS": "abc"},
		{"WORK_MAX_MS": "-1"},
	} {
		if _, err := loadConfig(func(k string) string { return bad[k] }); err == nil {
			t.Errorf("expected error for %v", bad)
		}
	}
}

func newTestServer(t *testing.T) *httptest.Server {
	t.Helper()
	cfg, _ := loadConfig(func(string) string { return "" })
	cfg.ItersPerMs = 10_000 // fixed: tests must not depend on calibration speed
	s, err := newServer(cfg, slog.New(slog.NewTextHandler(io.Discard, nil)))
	if err != nil {
		t.Fatal(err)
	}
	s.ready.Store(true)
	ts := httptest.NewServer(s.routes())
	t.Cleanup(ts.Close)
	return ts
}

func TestWorkEndpoint(t *testing.T) {
	ts := newTestServer(t)
	resp, err := http.Get(ts.URL + "/work?ms=5&parallel=2")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status %d", resp.StatusCode)
	}
	var body workResponse
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		t.Fatal(err)
	}
	if body.RequestedCPUMs != 5 || body.Parallel != 2 || body.Iterations != 50_000 {
		t.Fatalf("unexpected body: %+v", body)
	}
	if len(body.TraceID) != 32 || resp.Header.Get("X-Trace-Id") != body.TraceID {
		t.Fatalf("trace id not propagated: %q / %q", body.TraceID, resp.Header.Get("X-Trace-Id"))
	}
}

func TestWorkEndpointValidation(t *testing.T) {
	ts := newTestServer(t)
	for _, q := range []string{"ms=abc", "ms=-1", "ms=999999", "parallel=0", "parallel=99"} {
		resp, err := http.Get(ts.URL + "/work?" + q)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusBadRequest {
			t.Errorf("%s: expected 400, got %d", q, resp.StatusCode)
		}
	}
}

func TestTraceparentIsHonoured(t *testing.T) {
	ts := newTestServer(t)
	req, _ := http.NewRequest(http.MethodGet, ts.URL+"/work?ms=0", nil)
	const tid = "4bf92f3577b34da6a3ce929d0e0e4736"
	req.Header.Set("traceparent", "00-"+tid+"-00f067aa0ba902b7-01")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if got := resp.Header.Get("X-Trace-Id"); got != tid {
		t.Fatalf("expected trace id %s, got %s", tid, got)
	}
}

// TestMetricsExposeHistogramWithExemplars checks the observability contract:
// OpenMetrics output, the latency histogram with the agreed buckets, and
// trace_id exemplars.
func TestMetricsExposeHistogramWithExemplars(t *testing.T) {
	ts := newTestServer(t)
	for i := 0; i < 3; i++ {
		r, err := http.Get(ts.URL + "/work?ms=1")
		if err != nil {
			t.Fatal(err)
		}
		r.Body.Close()
	}
	req, _ := http.NewRequest(http.MethodGet, ts.URL+"/metrics", nil)
	req.Header.Set("Accept", "application/openmetrics-text;version=1.0.0")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(resp.Body)
	out := string(raw)

	for _, want := range []string{
		`http_server_request_duration_seconds_bucket{code="200",method="GET",route="/work",le="0.05"}`,
		`http_server_request_duration_seconds_bucket{code="200",method="GET",route="/work",le="5.0"}`,
		`# {trace_id="`,
		`incident_workload_calibration_iterations_per_ms{clock="configured"} 10000`,
		`incident_workload_gomaxprocs`,
		`incident_workload_work_cpu_seconds_bucket`,
		`http_server_requests_in_flight`,
		`http_server_requests_total{code="200",method="GET",route="/work"} 3`,
	} {
		if !strings.Contains(out, want) {
			t.Errorf("metrics output missing %q", want)
		}
	}
}

func TestReadiness(t *testing.T) {
	cfg, _ := loadConfig(func(string) string { return "" })
	cfg.ItersPerMs = 1000
	s, _ := newServer(cfg, slog.New(slog.NewTextHandler(io.Discard, nil)))
	h := s.routes()

	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/readyz", nil))
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 before ready, got %d", rec.Code)
	}
	s.ready.Store(true)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/readyz", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 when ready, got %d", rec.Code)
	}
}

// Ensure histogram observations land in the instrumented route label only.
func TestRouteLabelIsBounded(t *testing.T) {
	cfg, _ := loadConfig(func(string) string { return "" })
	cfg.ItersPerMs = 1000
	s, _ := newServer(cfg, slog.New(slog.NewTextHandler(io.Discard, nil)))
	h := s.routes()
	for _, q := range []string{"/work?ms=1", "/work?ms=2", "/work?ms=3&x=y"} {
		h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, q, nil))
	}
	mfs, err := s.metrics.Registry.Gather()
	if err != nil {
		t.Fatal(err)
	}
	for _, mf := range mfs {
		if mf.GetName() != "http_server_request_duration_seconds" {
			continue
		}
		if n := len(mf.GetMetric()); n != 1 {
			t.Fatalf("expected one series, got %d", n)
		}
		assertLabel(t, mf.GetMetric()[0], "route", "/work")
	}
}

func assertLabel(t *testing.T, m *dto.Metric, name, want string) {
	t.Helper()
	for _, l := range m.GetLabel() {
		if l.GetName() == name {
			if l.GetValue() != want {
				t.Fatalf("label %s = %q, want %q", name, l.GetValue(), want)
			}
			return
		}
	}
	t.Fatalf("label %s not found", name)
}
