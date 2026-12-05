package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"math"
	"net"
	"net/http"
	"net/http/httptest"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	dto "github.com/prometheus/client_model/go"
)

func quietLog() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

// testConfig returns defaults with a fixed calibration: tests must not depend
// on calibration speed.
func testConfig(t *testing.T, env map[string]string) Config {
	t.Helper()
	cfg, err := loadConfig(func(k string) string { return env[k] })
	if err != nil {
		t.Fatal(err)
	}
	if cfg.ItersPerMs == 0 {
		cfg.ItersPerMs = 10_000
	}
	return cfg
}

func newTestServer(t *testing.T, cfg Config) (*Server, *httptest.Server) {
	t.Helper()
	s, err := newServer(cfg, quietLog())
	if err != nil {
		t.Fatal(err)
	}
	s.ready.Store(true)
	ts := httptest.NewServer(s.routes())
	t.Cleanup(ts.Close)
	return s, ts
}

func get(t *testing.T, url string, hdr map[string]string) *http.Response {
	t.Helper()
	req, _ := http.NewRequest(http.MethodGet, url, nil)
	for k, v := range hdr {
		req.Header.Set(k, v)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { resp.Body.Close() })
	return resp
}

func TestLoadConfig(t *testing.T) {
	c, err := loadConfig(func(string) string { return "" })
	if err != nil {
		t.Fatal(err)
	}
	if c.Addr != ":8080" || c.MaxWorkMs != 2000 || c.MaxParallel != 8 || c.ItersPerMs != 0 || c.LogRequests ||
		c.ShutdownTimeout != 10*time.Second {
		t.Fatalf("unexpected defaults: %+v", c)
	}
	env := map[string]string{
		"WORK_ITERATIONS_PER_MS": "123", "WORK_MAX_MS": "500", "WORK_MAX_PARALLEL": "3",
		"LISTEN_ADDR": "127.0.0.1:9999", "LOG_REQUESTS": "true",
	}
	c, err = loadConfig(func(k string) string { return env[k] })
	if err != nil {
		t.Fatal(err)
	}
	if c.ItersPerMs != 123 || c.MaxWorkMs != 500 || c.MaxParallel != 3 || c.Addr != "127.0.0.1:9999" || !c.LogRequests {
		t.Fatalf("env not applied: %+v", c)
	}
	for _, bad := range []map[string]string{
		{"WORK_ITERATIONS_PER_MS": "0"},
		{"WORK_ITERATIONS_PER_MS": "abc"},
		{"WORK_ITERATIONS_PER_MS": "-5"},
		{"WORK_MAX_MS": "-1"},
		{"WORK_MAX_MS": "0"},
		{"WORK_MAX_PARALLEL": "x"},
		{"WORK_MAX_PARALLEL": "0"},
	} {
		if _, err := loadConfig(func(k string) string { return bad[k] }); err == nil {
			t.Errorf("expected error for %v", bad)
		}
	}
}

// The service must refuse to start with settings that could wrap the work
// amount (reviewer blocker 1), and accept the largest settings that fit.
func TestStartupRejectsOverflowingCalibration(t *testing.T) {
	cfg := testConfig(t, map[string]string{"WORK_ITERATIONS_PER_MS": "9223372036854775808", "WORK_MAX_MS": "2"})
	if _, err := newServer(cfg, quietLog()); err == nil {
		t.Fatal("expected startup error: 2 ms × 2^63 iterations overflows uint64")
	}
	cfg.ItersPerMs = math.MaxUint64 / 2
	if _, err := newServer(cfg, quietLog()); err != nil {
		t.Fatalf("largest non-overflowing calibration must be accepted: %v", err)
	}
}

func TestWorkEndpoint(t *testing.T) {
	_, ts := newTestServer(t, testConfig(t, nil))
	resp := get(t, ts.URL+"/work?ms=5&parallel=2", nil)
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
	if want := strconv.FormatUint(expectedChecksum(50_000, 2), 16); body.Checksum != want {
		t.Fatalf("checksum %s, want %s: work not executed as requested", body.Checksum, want)
	}
	if body.CPUMs < 0 {
		t.Fatalf("CPU should be measurable on this platform, got %v", body.CPUMs)
	}
	if len(body.TraceID) != 32 || resp.Header.Get("X-Trace-Id") != body.TraceID {
		t.Fatalf("trace id not propagated: %q / %q", body.TraceID, resp.Header.Get("X-Trace-Id"))
	}
}

func TestWorkEndpointReportsUnknownCPU(t *testing.T) {
	s, ts := newTestServer(t, testConfig(t, nil))
	withClock(t, failAfter(0))
	resp := get(t, ts.URL+"/work?ms=2", nil)
	var body workResponse
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != http.StatusOK || body.CPUMs != -1 || body.Iterations != 20_000 {
		t.Fatalf("status %d body %+v: want 200, cpu_ms=-1, full work", resp.StatusCode, body)
	}
	if n := histogramCount(t, s, "incident_workload_work_cpu_seconds"); n != 0 {
		t.Fatalf("a failed CPU measurement must not be observed; got %d observations", n)
	}
}

func TestWorkEndpointValidation(t *testing.T) {
	cfg := testConfig(t, map[string]string{"WORK_MAX_MS": "100", "WORK_MAX_PARALLEL": "2"})
	_, ts := newTestServer(t, cfg)
	bad := []string{
		"ms=abc", "ms=-1", "ms=1.5", "ms=101", "ms=999999999999999999999",
		"ms=", "parallel=", "ms=%ZZ", "parallel=%G1", "ms=1&ms=2",
		"parallel=0", "parallel=3", // custom WORK_MAX_PARALLEL=2 is enforced
	}
	for _, q := range bad {
		if code := get(t, ts.URL+"/work?"+q, nil).StatusCode; code != http.StatusBadRequest {
			t.Errorf("%q: expected 400, got %d", q, code)
		}
	}
	for _, q := range []string{"", "ms=0", "ms=100", "parallel=2", "ms=1&parallel=1", "ms=1&x=y"} {
		if code := get(t, ts.URL+"/work?"+q, nil).StatusCode; code != http.StatusOK {
			t.Errorf("%q: expected 200, got %d", q, code)
		}
	}
}

func TestTraceparent(t *testing.T) {
	const tid = "4bf92f3577b34da6a3ce929d0e0e4736"
	valid := "00-" + tid + "-00f067aa0ba902b7-01"
	if id, ok := parseTraceparent(valid); !ok || id != tid {
		t.Fatalf("valid header rejected: %q %v", id, ok)
	}
	invalid := []string{
		"",
		"01-" + tid + "-00f067aa0ba902b7-01", // unsupported version
		"ff-" + tid + "-00f067aa0ba902b7-01", // forbidden version
		"00-" + strings.ToUpper(tid) + "-00f067aa0ba902b7-01", // uppercase
		"00-" + strings.Repeat("0", 32) + "-00f067aa0ba902b7-01",
		"00-" + tid + "-0000000000000000-01",       // zero parent id
		"00-" + tid + "-00f067aa0ba902-01",         // short parent id
		"00-" + tid + "-00f067aa0ba902zz-01",       // non-hex parent id
		"00-" + tid + "-00f067aa0ba902b7-1",        // short flags
		"00-" + tid + "-00f067aa0ba902b7-0g",       // non-hex flags
		"00-" + tid + "-00f067aa0ba902b7-01-extra", // extra field for v00
		"00-" + tid[:31] + "-00f067aa0ba902b7-01",  // short trace id
	}
	for _, h := range invalid {
		if _, ok := parseTraceparent(h); ok {
			t.Errorf("accepted invalid traceparent %q", h)
		}
	}

	// End to end: the exemplar carries the honoured id for a valid header and
	// a fresh id (equal to the response header) for an invalid one.
	for _, tc := range []struct {
		header string
		honour bool
	}{{valid, true}, {invalid[3], false}, {invalid[5], false}} {
		s, ts := newTestServer(t, testConfig(t, nil))
		resp := get(t, ts.URL+"/work?ms=0", map[string]string{"traceparent": tc.header})
		got := resp.Header.Get("X-Trace-Id")
		if tc.honour != (got == tid) {
			t.Errorf("header %q: X-Trace-Id %q, honour=%v", tc.header, got, tc.honour)
		}
		if len(got) != 32 || !isLowerHex(got) {
			t.Errorf("header %q: bad generated id %q", tc.header, got)
		}
		if ex := workExemplarTraceIDs(t, s); !slices.Equal(ex, []string{got}) {
			t.Errorf("header %q: exemplar trace ids %v, want [%s]", tc.header, ex, got)
		}
	}
}

// gather returns the metric families by name.
func gather(t *testing.T, s *Server) map[string]*dto.MetricFamily {
	t.Helper()
	mfs, err := s.metrics.Registry.Gather()
	if err != nil {
		t.Fatal(err)
	}
	out := map[string]*dto.MetricFamily{}
	for _, mf := range mfs {
		out[mf.GetName()] = mf
	}
	return out
}

func labels(m *dto.Metric) map[string]string {
	out := map[string]string{}
	for _, l := range m.GetLabel() {
		out[l.GetName()] = l.GetValue()
	}
	return out
}

func histogramCount(t *testing.T, s *Server, name string) uint64 {
	t.Helper()
	mf, ok := gather(t, s)[name]
	if !ok {
		t.Fatalf("metric family %s missing", name)
	}
	var n uint64
	for _, m := range mf.GetMetric() {
		n += m.GetHistogram().GetSampleCount()
	}
	return n
}

func workExemplarTraceIDs(t *testing.T, s *Server) []string {
	t.Helper()
	var ids []string
	for _, m := range gather(t, s)["http_server_request_duration_seconds"].GetMetric() {
		if labels(m)["route"] != "/work" {
			continue
		}
		for _, b := range m.GetHistogram().GetBucket() {
			if ex := b.GetExemplar(); ex != nil {
				for _, l := range ex.GetLabel() {
					if l.GetName() == "trace_id" && !slices.Contains(ids, l.GetValue()) {
						ids = append(ids, l.GetValue())
					}
				}
			}
		}
	}
	return ids
}

// TestMetricsContract checks SPEC-002 FR-004 on the parsed registry: exact
// families, exact buckets, labels, exemplar linkage, and the OpenMetrics
// exposition format.
func TestMetricsContract(t *testing.T) {
	s, ts := newTestServer(t, testConfig(t, nil))
	for i := 0; i < 3; i++ {
		get(t, ts.URL+"/work?ms=1", nil)
	}
	get(t, ts.URL+"/work?ms=abc", nil)
	get(t, ts.URL+"/healthz", nil)
	get(t, ts.URL+"/readyz", nil)
	get(t, ts.URL+"/no/such/path", nil)
	post, err := http.Post(ts.URL+"/work", "text/plain", nil) // mux-generated 405
	if err != nil {
		t.Fatal(err)
	}
	post.Body.Close()
	odd, _ := http.NewRequest("BREW", ts.URL+"/work", nil)
	if r, err := http.DefaultClient.Do(odd); err == nil {
		r.Body.Close()
	}

	fams := gather(t, s)
	custom := []string{
		"http_server_request_duration_seconds", "http_server_requests_total",
		"incident_workload_work_cpu_seconds", "incident_workload_calibration_iterations_per_ms",
		"incident_workload_gomaxprocs", "incident_workload_build_info",
	}
	var gotCustom []string
	var goSeen, processSeen bool
	for name := range fams {
		switch {
		case strings.HasPrefix(name, "go_"):
			goSeen = true
		case strings.HasPrefix(name, "process_"):
			processSeen = true
		default:
			gotCustom = append(gotCustom, name)
		}
	}
	slices.Sort(gotCustom)
	slices.Sort(custom)
	if !slices.Equal(gotCustom, custom) {
		t.Errorf("custom families %v, want exactly %v", gotCustom, custom)
	}
	if !goSeen || !processSeen {
		t.Errorf("runtime collectors missing: go=%v process=%v", goSeen, processSeen)
	}

	// Exact buckets on every latency series.
	for _, m := range fams["http_server_request_duration_seconds"].GetMetric() {
		var bounds []float64
		for _, b := range m.GetHistogram().GetBucket() {
			bounds = append(bounds, b.GetUpperBound())
		}
		if !slices.Equal(bounds, latencyBuckets) {
			t.Fatalf("buckets %v, want %v", bounds, latencyBuckets)
		}
	}

	// Every request is counted with bounded labels.
	want := map[[3]string]float64{
		{"GET", "/work", "200"}:       3,
		{"GET", "/work", "400"}:       1,
		{"GET", "/healthz", "200"}:    1,
		{"GET", "/readyz", "200"}:     1,
		{"GET", "unmatched", "404"}:   1,
		{"POST", "unmatched", "405"}:  1,
		{"OTHER", "unmatched", "405"}: 1,
	}
	got := map[[3]string]float64{}
	for _, m := range fams["http_server_requests_total"].GetMetric() {
		l := labels(m)
		got[[3]string{l["method"], l["route"], l["code"]}] = m.GetCounter().GetValue()
	}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("requests_total%v = %v, want %v (all: %v)", k, got[k], v, got)
		}
	}

	if n := histogramCount(t, s, "incident_workload_work_cpu_seconds"); n != 3 {
		t.Errorf("work_cpu_seconds observations %d, want 3 (valid /work requests only)", n)
	}
	if len(workExemplarTraceIDs(t, s)) == 0 {
		t.Error("no trace_id exemplars on /work latency buckets")
	}
	cal := fams["incident_workload_calibration_iterations_per_ms"].GetMetric()[0]
	if labels(cal)["clock"] != "configured" || cal.GetGauge().GetValue() != 10_000 {
		t.Errorf("calibration gauge %v", cal)
	}

	// Exposition: OpenMetrics content type, exemplars rendered, EOF marker.
	resp := get(t, ts.URL+"/metrics", map[string]string{"Accept": "application/openmetrics-text;version=1.0.0"})
	raw, _ := io.ReadAll(resp.Body)
	if ct := resp.Header.Get("Content-Type"); !strings.HasPrefix(ct, "application/openmetrics-text") {
		t.Errorf("content type %q", ct)
	}
	if out := string(raw); !strings.Contains(out, `# {trace_id="`) || !strings.HasSuffix(out, "# EOF\n") {
		t.Error("OpenMetrics output lacks exemplars or EOF marker")
	}
}

// Route labels stay bounded whatever the URL: only registered paths or
// "unmatched". Fails if the family is absent.
func TestRouteLabelIsBounded(t *testing.T) {
	s, ts := newTestServer(t, testConfig(t, nil))
	for _, p := range []string{"/work?ms=1", "/work?ms=2", "/work?ms=3&x=y", "/a", "/b/c", "/work/extra", "/WORK"} {
		get(t, ts.URL+p, nil)
	}
	mf, ok := gather(t, s)["http_server_request_duration_seconds"]
	if !ok || len(mf.GetMetric()) == 0 {
		t.Fatal("latency histogram missing")
	}
	routes := map[string]bool{}
	for _, m := range mf.GetMetric() {
		routes[labels(m)["route"]] = true
	}
	for r := range routes {
		if r != "/work" && r != routeUnmatched {
			t.Errorf("unexpected route label %q", r)
		}
	}
	if !routes["/work"] || !routes[routeUnmatched] {
		t.Errorf("routes %v", routes)
	}
}

// startServe runs s.serve on a random port and returns its address, a cancel
// func and a channel with serve's result.
func startServe(t *testing.T, s *Server, h http.Handler) (string, context.CancelFunc, <-chan error) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- s.serve(ctx, ln, h) }()
	return "http://" + ln.Addr().String(), cancel, done
}

func waitReady(t *testing.T, base string) {
	t.Helper()
	for i := 0; i < 200; i++ {
		if r, err := http.Get(base + "/readyz"); err == nil {
			r.Body.Close()
			if r.StatusCode == http.StatusOK {
				return
			}
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatal("server never became ready")
}

func TestReadinessLifecycle(t *testing.T) {
	s, err := newServer(testConfig(t, nil), quietLog())
	if err != nil {
		t.Fatal(err)
	}
	rec := httptest.NewRecorder()
	s.routes().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/readyz", nil))
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 before serving, got %d", rec.Code)
	}
	base, cancel, done := startServe(t, s, s.routes())
	waitReady(t, base)
	cancel()
	if err := <-done; err != nil {
		t.Fatalf("clean shutdown returned %v", err)
	}
	if s.ready.Load() {
		t.Fatal("readiness must be false after shutdown starts")
	}
}

// blockingHandler serves /block until release is closed, signalling started.
func blockingHandler(s *Server, started chan<- struct{}, release <-chan struct{}) http.Handler {
	mux := http.NewServeMux()
	mux.Handle("/", s.routes())
	mux.HandleFunc("GET /block", func(w http.ResponseWriter, _ *http.Request) {
		close(started)
		<-release
		_, _ = w.Write([]byte("done"))
	})
	return mux
}

// In-flight requests finish during graceful shutdown, and readiness is
// already false while they drain.
func TestShutdownDrainsInFlight(t *testing.T) {
	s, _ := newServer(testConfig(t, nil), quietLog())
	started, release := make(chan struct{}), make(chan struct{})
	base, cancel, done := startServe(t, s, blockingHandler(s, started, release))
	waitReady(t, base)

	type result struct {
		code int
		body string
		err  error
	}
	res := make(chan result, 1)
	go func() {
		r, err := http.Get(base + "/block")
		if err != nil {
			res <- result{err: err}
			return
		}
		b, _ := io.ReadAll(r.Body)
		r.Body.Close()
		res <- result{code: r.StatusCode, body: string(b)}
	}()
	<-started
	cancel()
	for s.ready.Load() { // shutdown has begun once readiness drops
		time.Sleep(time.Millisecond)
	}
	select {
	case err := <-done:
		t.Fatalf("serve returned (%v) while a request was still in flight", err)
	default:
	}
	close(release)
	if r := <-res; r.err != nil || r.code != http.StatusOK || r.body != "done" {
		t.Fatalf("in-flight request did not complete: %+v", r)
	}
	if err := <-done; err != nil {
		t.Fatalf("graceful shutdown returned %v", err)
	}
}

// A request that outlives ShutdownTimeout makes serve return a deadline error.
func TestShutdownDeadlineIsEnforced(t *testing.T) {
	cfg := testConfig(t, nil)
	cfg.ShutdownTimeout = 50 * time.Millisecond
	s, _ := newServer(cfg, quietLog())
	started, release := make(chan struct{}), make(chan struct{})
	defer close(release)
	base, cancel, done := startServe(t, s, blockingHandler(s, started, release))
	waitReady(t, base)
	go func() {
		if r, err := http.Get(base + "/block"); err == nil {
			r.Body.Close()
		}
	}()
	<-started
	cancel()
	if err := <-done; !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected deadline exceeded, got %v", err)
	}
}
