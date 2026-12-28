package tracing_test

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/trace"

	"github.com/kingswanzy2020/ticketdrop/pkg/platform/tracing"
	"github.com/kingswanzy2020/ticketdrop/pkg/platform/tracing/tracingtest"
)

const sent = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"

func quiet() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

func TestOffWithoutAnEndpoint(t *testing.T) {
	t.Setenv(tracing.EndpointEnv, "")
	stop, err := tracing.Start(context.Background(), "orders", "dev", quiet())
	if err != nil {
		t.Fatal(err)
	}

	// Even when a caller sends a trace, nothing is recorded or passed on.
	ctx := tracing.WithParent(context.Background(), sent)
	ctx, span := tracing.Span(ctx, "work", trace.SpanKindInternal)
	defer span.End()
	if span.IsRecording() {
		t.Error("span is recording")
	}
	if got := tracing.ID(ctx); got != "" {
		t.Errorf("ID = %q, want none", got)
	}
	if got := tracing.Parent(ctx); got != "" {
		t.Errorf("Parent = %q, want none", got)
	}
	if err := stop(context.Background()); err != nil {
		t.Error(err)
	}
}

// A collector that isn't there must not hold up a start or a shutdown.
func TestDeadCollectorDoesNotBlock(t *testing.T) {
	provider, propagator, handler := otel.GetTracerProvider(), otel.GetTextMapPropagator(), otel.GetErrorHandler()
	t.Cleanup(func() {
		otel.SetTracerProvider(provider)
		otel.SetTextMapPropagator(propagator)
		otel.SetErrorHandler(handler)
	})
	t.Setenv(tracing.EndpointEnv, "http://127.0.0.1:1")

	start := time.Now()
	stop, err := tracing.Start(context.Background(), "orders", "dev", quiet())
	if err != nil {
		t.Fatal(err)
	}
	_, span := tracing.Span(context.Background(), "work", trace.SpanKindInternal)
	if !span.IsRecording() {
		t.Error("tracing is not on")
	}
	span.End()
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	_ = stop(ctx)
	if took := time.Since(start); took > 2*time.Second {
		t.Errorf("start and stop took %s", took)
	}
}

func TestParentRoundTrip(t *testing.T) {
	tracingtest.Record(t)

	ctx := tracing.WithParent(context.Background(), sent)
	if got := tracing.Parent(ctx); got != sent {
		t.Errorf("Parent = %q, want %q", got, sent)
	}
	if got, want := tracing.ID(ctx), "0af7651916cd43dd8448eb211c80319c"; got != want {
		t.Errorf("ID = %q, want %q", got, want)
	}
	for _, bad := range []string{"", "nonsense", "00-0-0-01"} {
		if got := tracing.ID(tracing.WithParent(context.Background(), bad)); got != "" {
			t.Errorf("WithParent(%q) gave trace %q, want none", bad, got)
		}
	}
}

func TestTransport(t *testing.T) {
	var got string
	status := http.StatusOK
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got = r.Header.Get("traceparent")
		w.WriteHeader(status)
	}))
	defer srv.Close()
	client := &http.Client{Transport: tracing.Transport(http.DefaultTransport)}

	tests := []struct {
		name   string
		status int
		want   codes.Code
	}{
		{"ok", http.StatusOK, codes.Unset},
		{"sold out is an answer, not an error", http.StatusConflict, codes.Unset},
		{"server error", http.StatusBadGateway, codes.Error},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			rec := tracingtest.Record(t)
			status = tt.status
			req, _ := http.NewRequest(http.MethodGet, srv.URL+"/v1/orders/42", nil)
			resp, err := client.Do(req)
			if err != nil {
				t.Fatal(err)
			}
			resp.Body.Close()

			span := tracingtest.Named(t, rec, "GET 127.0.0.1")
			if span.Status().Code != tt.want {
				t.Errorf("span status = %v, want %v", span.Status().Code, tt.want)
			}
			if want := tracing.Parent(trace.ContextWithSpanContext(context.Background(), span.SpanContext())); got != want {
				t.Errorf("server saw traceparent %q, want the span's %q", got, want)
			}
			if len(req.Header) != 0 {
				t.Errorf("the caller's request was changed: %v", req.Header)
			}
		})
	}
}

func TestFail(t *testing.T) {
	rec := tracingtest.Record(t)
	_, good := tracing.Span(context.Background(), "good", trace.SpanKindInternal)
	tracing.Fail(good, nil)
	good.End()
	_, bad := tracing.Span(context.Background(), "bad", trace.SpanKindInternal)
	tracing.Fail(bad, errors.New("provider down"))
	bad.End()

	if s := tracingtest.Named(t, rec, "good").Status(); s.Code != codes.Unset {
		t.Errorf("good: status %v", s)
	}
	if s := tracingtest.Named(t, rec, "bad").Status(); s.Code != codes.Error || s.Description != "provider down" {
		t.Errorf("bad: status %v", s)
	}
}
