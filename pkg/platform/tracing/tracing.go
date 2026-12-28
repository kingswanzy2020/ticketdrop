// Package tracing records what a request does as OpenTelemetry spans and
// carries its trace across every hop: the HTTP calls between services and the
// events they publish.
//
// It is off unless OTEL_EXPORTER_OTLP_ENDPOINT is set. Off, spans are not
// recorded, no header or event field is added, and nothing is logged about
// them, so callers never have to ask whether it is on.
package tracing

import (
	"context"
	"fmt"
	"log/slog"
	"net/http"
	"os"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracegrpc"
	"go.opentelemetry.io/otel/propagation"
	"go.opentelemetry.io/otel/sdk/resource"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/trace"
)

// EndpointEnv names the setting that turns tracing on: the collector's address
// for OTLP over gRPC, such as http://otel-collector.monitoring:4317. The
// exporter and the SDK read it, and OpenTelemetry's other standard variables
// (OTEL_TRACES_SAMPLER, for one), themselves.
const EndpointEnv = "OTEL_EXPORTER_OTLP_ENDPOINT"

const scope = "github.com/kingswanzy2020/ticketdrop/pkg/platform/tracing"

// Start sets tracing up for a service. The function it returns sends the spans
// still waiting and stops; it does nothing when tracing is off.
//
// Spans are sent in the background. A collector that is slow or down costs
// spans, never a request: Start does not wait for it, and once the queue is
// full new spans are dropped.
func Start(ctx context.Context, service, version string, log *slog.Logger) (stop func(context.Context) error, err error) {
	off := func(context.Context) error { return nil }
	if os.Getenv(EndpointEnv) == "" {
		return off, nil
	}
	exporter, err := otlptracegrpc.New(ctx)
	if err != nil {
		return off, fmt.Errorf("trace exporter: %w", err)
	}
	// In Kubernetes the host name is the pod's name.
	host, _ := os.Hostname()
	// Failures to send are reported here, in the service's own log format.
	otel.SetErrorHandler(otel.ErrorHandlerFunc(func(err error) {
		log.Warn("tracing", "error", err)
	}))
	provider := sdktrace.NewTracerProvider(
		sdktrace.WithBatcher(exporter),
		sdktrace.WithResource(resource.NewSchemaless(
			attribute.String("service.name", service),
			attribute.String("service.version", version),
			attribute.String("host.name", host),
		)),
	)
	otel.SetTracerProvider(provider)
	otel.SetTextMapPropagator(propagation.TraceContext{})
	return provider.Shutdown, nil
}

// Span starts a span as a child of the one in ctx, or a new trace when there
// is none. The caller must End it.
func Span(ctx context.Context, name string, kind trace.SpanKind, attrs ...attribute.KeyValue) (context.Context, trace.Span) {
	return otel.Tracer(scope).Start(ctx, name, trace.WithSpanKind(kind), trace.WithAttributes(attrs...))
}

// Fail marks span as failed with err. A nil err changes nothing.
func Fail(span trace.Span, err error) {
	if err != nil {
		span.RecordError(err)
		span.SetStatus(codes.Error, err.Error())
	}
}

// ID returns the trace ID in ctx, or "" when there is none.
func ID(ctx context.Context) string {
	if sc := trace.SpanContextFromContext(ctx); sc.HasTraceID() {
		return sc.TraceID().String()
	}
	return ""
}

// The W3C name for the value that identifies a trace and the span to continue
// from. It is the HTTP header's name, and the field's in an event.
const traceparent = "traceparent"

// Parent returns the traceparent for ctx, to store with something that will be
// picked up later by another process. It is "" when ctx is not being traced.
func Parent(ctx context.Context) string {
	c := propagation.MapCarrier{}
	otel.GetTextMapPropagator().Inject(ctx, c)
	return c[traceparent]
}

// WithParent returns a context that continues the trace in a traceparent. An
// empty or malformed one leaves ctx as it was.
func WithParent(ctx context.Context, parent string) context.Context {
	return otel.GetTextMapPropagator().Extract(ctx, propagation.MapCarrier{traceparent: parent})
}

// FromRequest returns r's context, continuing the trace its caller sent.
func FromRequest(r *http.Request) context.Context {
	return otel.GetTextMapPropagator().Extract(r.Context(), propagation.HeaderCarrier(r.Header))
}

// Transport records a span for each request sent through next, and passes the
// trace on to the service it calls.
func Transport(next http.RoundTripper) http.RoundTripper {
	return transport{next}
}

type transport struct {
	next http.RoundTripper
}

func (t transport) RoundTrip(r *http.Request) (*http.Response, error) {
	// The host is the service's name, so the span says who is being waited on.
	// The path stays out of the name: it can hold an ID.
	ctx, span := Span(r.Context(), r.Method+" "+r.URL.Hostname(), trace.SpanKindClient,
		attribute.String("http.request.method", r.Method),
		attribute.String("server.address", r.URL.Hostname()),
		attribute.String("url.path", r.URL.Path),
	)
	defer span.End()

	// A RoundTripper must not modify the request it was given.
	r = r.Clone(ctx)
	otel.GetTextMapPropagator().Inject(ctx, propagation.HeaderCarrier(r.Header))

	resp, err := t.next.RoundTrip(r)
	if err != nil {
		Fail(span, err)
		return resp, err
	}
	span.SetAttributes(attribute.Int("http.response.status_code", resp.StatusCode))
	if resp.StatusCode >= 500 {
		span.SetStatus(codes.Error, resp.Status)
	}
	return resp, nil
}
