package events

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/sns"
	"github.com/aws/aws-sdk-go-v2/service/sqs"
	sqstypes "github.com/aws/aws-sdk-go-v2/service/sqs/types"
	"github.com/prometheus/client_golang/prometheus"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/trace"

	"github.com/kingswanzy2020/ticketdrop/pkg/platform/tracing"
	"github.com/kingswanzy2020/ticketdrop/pkg/platform/tracing/tracingtest"
)

// bus returns a publisher and a consumer whose AWS is a local server. What was
// last published is in body.
func bus(t *testing.T, handler Handler) (p *SNSPublisher, c *Consumer, body *string) {
	t.Helper()
	body = new(string)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-Amz-Target") != "" { // SQS: DeleteMessage
			w.Header().Set("Content-Type", "application/x-amz-json-1.0")
			fmt.Fprint(w, `{}`)
			return
		}
		*body = r.FormValue("Message")
		w.Header().Set("Content-Type", "text/xml")
		fmt.Fprint(w, `<PublishResponse><PublishResult><MessageId>1</MessageId></PublishResult></PublishResponse>`)
	}))
	t.Cleanup(server.Close)
	creds := aws.CredentialsProviderFunc(func(context.Context) (aws.Credentials, error) {
		return aws.Credentials{AccessKeyID: "test", SecretAccessKey: "test"}, nil
	})
	m := NewMetrics(prometheus.NewRegistry())
	return &SNSPublisher{
		Client:   sns.New(sns.Options{Region: "us-east-1", BaseEndpoint: &server.URL, Credentials: creds}),
		TopicARN: "topic", Metrics: m,
	}, &Consumer{
		Client:   sqs.New(sqs.Options{Region: "us-east-1", BaseEndpoint: &server.URL, Credentials: creds}),
		QueueURL: server.URL + "/queue", Handler: handler, Metrics: m, Timeout: time.Second,
		Log: slog.New(slog.NewTextHandler(io.Discard, nil)),
	}, body
}

func message(body string) sqstypes.Message {
	return sqstypes.Message{Body: aws.String(body), MessageId: aws.String("m"), ReceiptHandle: aws.String("r")}
}

// An event written during a request, stored, published later by the relay and
// handled by another service: still one trace, and what the handler publishes
// next continues it.
func TestOneTraceThroughAnEvent(t *testing.T) {
	rec := tracingtest.Record(t)
	var next Event
	p, c, body := bus(t, func(ctx context.Context, _ Event) (err error) {
		next, err = New(ctx, "payments", "payment.succeeded", nil)
		return err
	})

	ctx, request := tracing.Span(context.Background(), "POST /v1/orders", trace.SpanKindServer)
	e, err := New(ctx, "orders", "order.created", map[string]string{"order_id": "42"})
	if err != nil {
		t.Fatal(err)
	}
	request.End()

	// The outbox keeps the event as JSON, and the relay has no request's context.
	stored, _ := json.Marshal(e)
	var read Event
	if err := json.Unmarshal(stored, &read); err != nil {
		t.Fatal(err)
	}
	if err := p.Publish(context.Background(), read); err != nil {
		t.Fatal(err)
	}
	c.handle(context.Background(), message(*body))

	publish := tracingtest.Named(t, rec, "publish order.created")
	handle := tracingtest.Named(t, rec, "handle order.created")
	if publish.Parent().SpanID() != request.SpanContext().SpanID() {
		t.Error("publish is not under the request that wrote the event")
	}
	if handle.Parent().SpanID() != publish.SpanContext().SpanID() {
		t.Error("handle is not under publish")
	}
	if got, want := handle.SpanContext().TraceID(), request.SpanContext().TraceID(); got != want {
		t.Errorf("handled in trace %s, want %s", got, want)
	}
	if want := tracing.Parent(trace.ContextWithSpanContext(context.Background(), handle.SpanContext())); next.TraceParent != want {
		t.Errorf("the next event's parent = %q, want the handler's %q", next.TraceParent, want)
	}
}

func TestHandleSpanResult(t *testing.T) {
	tests := []struct {
		name   string
		err    error
		status codes.Code
		result string
	}{
		{"ok", nil, codes.Unset, "ok"},
		{"a redelivery is not a failure", ErrDuplicate, codes.Unset, "duplicate"},
		{"error", errors.New("provider down"), codes.Error, ""},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			rec := tracingtest.Record(t)
			_, c, _ := bus(t, func(context.Context, Event) error { return tt.err })
			c.handle(context.Background(), message(`{"id":"1","type":"order.created"}`))

			span := tracingtest.Named(t, rec, "handle order.created")
			if got := span.Status().Code; got != tt.status {
				t.Errorf("status = %v, want %v", got, tt.status)
			}
			var result string
			for _, a := range span.Attributes() {
				if a.Key == "event.result" {
					result = a.Value.AsString()
				}
			}
			if result != tt.result {
				t.Errorf("event.result = %q, want %q", result, tt.result)
			}
		})
	}
}

// With tracing off an event is what it was before there was any tracing.
func TestEventUnchangedWhenOff(t *testing.T) {
	p, _, body := bus(t, nil)
	e, err := New(context.Background(), "orders", "order.created", nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := p.Publish(context.Background(), e); err != nil {
		t.Fatal(err)
	}
	if *body == "" || strings.Contains(*body, "traceparent") {
		t.Errorf("published %q", *body)
	}
}
