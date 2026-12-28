package httpx

import (
	"bytes"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"go.opentelemetry.io/otel/codes"

	"github.com/kingswanzy2020/ticketdrop/pkg/platform/logging"
	"github.com/kingswanzy2020/ticketdrop/pkg/platform/tracing/tracingtest"
)

// One service calling another: a single trace, each span under the one before.
func TestOneTraceAcrossACall(t *testing.T) {
	rec := tracingtest.Record(t)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))

	inner := http.NewServeMux()
	inner.HandleFunc("POST /internal/v1/holds/{id}", func(http.ResponseWriter, *http.Request) {})
	inventory := httptest.NewServer(Wrap(inner, log, NewMetrics(prometheus.NewRegistry())))
	defer inventory.Close()

	client := NewClient(time.Second)
	outer := http.NewServeMux()
	outer.HandleFunc("POST /v1/orders", func(_ http.ResponseWriter, r *http.Request) {
		req, _ := http.NewRequestWithContext(r.Context(), http.MethodPost, inventory.URL+"/internal/v1/holds/42", nil)
		resp, err := client.Do(req)
		if err != nil {
			t.Error(err)
			return
		}
		resp.Body.Close()
	})
	Wrap(outer, log, NewMetrics(prometheus.NewRegistry())).
		ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodPost, "/v1/orders", nil))
	inventory.Close() // waits for the inner handler, so its span has ended

	order := tracingtest.Named(t, rec, "POST /v1/orders")
	call := tracingtest.Named(t, rec, "POST 127.0.0.1")
	hold := tracingtest.Named(t, rec, "POST /internal/v1/holds/{id}")
	if order.Parent().IsValid() {
		t.Error("the first span has a parent")
	}
	if call.Parent().SpanID() != order.SpanContext().SpanID() {
		t.Error("the call is not under the request that made it")
	}
	if hold.Parent().SpanID() != call.SpanContext().SpanID() || hold.SpanContext().TraceID() != order.SpanContext().TraceID() {
		t.Error("the called service did not continue the trace")
	}
}

func TestWrapSpanStatus(t *testing.T) {
	tests := []struct {
		name    string
		handler http.HandlerFunc
		want    codes.Code
	}{
		{"sold out", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusConflict) }, codes.Unset},
		{"unavailable", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusServiceUnavailable) }, codes.Error},
		{"panic", func(http.ResponseWriter, *http.Request) { panic("boom") }, codes.Error},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			rec := tracingtest.Record(t)
			h, _ := wrap(tt.handler)
			h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/some/path", nil))
			// No route matched, so the name is the method and not the path.
			if got := tracingtest.Named(t, rec, "GET").Status().Code; got != tt.want {
				t.Errorf("status = %v, want %v", got, tt.want)
			}
		})
	}
}

// The trace ID reaches the log line, which is how a line leads to its trace.
func TestTraceIDInLogs(t *testing.T) {
	rec := tracingtest.Record(t)
	var out bytes.Buffer
	h := Wrap(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(500) }),
		logging.To(&out, "orders"), NewMetrics(prometheus.NewRegistry()))
	h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/", nil))

	id := tracingtest.Named(t, rec, "GET").SpanContext().TraceID().String()
	if want := `"trace_id":"` + id + `"`; !bytes.Contains(out.Bytes(), []byte(want)) {
		t.Errorf("log line %s has no %s", out.String(), want)
	}
}
