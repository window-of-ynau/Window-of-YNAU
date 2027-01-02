package proxy

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"time"
)

// UpstreamKind identifies a server-managed upstream capability family.
type UpstreamKind string

const (
	UpstreamChatCompletions   UpstreamKind = "openai_completions"
	UpstreamChatResponses     UpstreamKind = "openai_responses"
	UpstreamAnthropicMessages UpstreamKind = "anthropic_messages"
	UpstreamGeminiGenerate    UpstreamKind = "gemini_generate"
	UpstreamSearch            UpstreamKind = "search"
	UpstreamEmbedding         UpstreamKind = "embedding"
	UpstreamRerank            UpstreamKind = "rerank"
)

// UpstreamTarget holds the resolved upstream endpoint and server-side credential.
type UpstreamTarget struct {
	URL           string
	APIKey        string
	AuthHeader    string
	ExtraHeaders  map[string]string
	UpstreamModel string
	Provider      string
	ChannelID     string
}

// UpstreamRequest describes a single upstream acquisition request.
type UpstreamRequest struct {
	Kind     UpstreamKind
	Protocol string
	Model    string
	Attempt  int
}

// UpstreamOutcome reports the result of an upstream call back to the pool
// for health scoring, circuit breaking, or channel failover.
type UpstreamOutcome struct {
	Success    bool
	StatusCode int
	Retryable  bool
	Latency    time.Duration
	ErrReason  string
}

// UpstreamLease binds a selected UpstreamTarget with an optional outcome reporter.
type UpstreamLease struct {
	Target UpstreamTarget
	Report func(UpstreamOutcome)
}

// NewUpstreamLease constructs an UpstreamLease whose Report callback is invoked at most once.
func NewUpstreamLease(target UpstreamTarget, report func(UpstreamOutcome)) UpstreamLease {
	if report == nil {
		return UpstreamLease{Target: target}
	}
	var once sync.Once
	return UpstreamLease{
		Target: target,
		Report: func(outcome UpstreamOutcome) {
			once.Do(func() {
				report(outcome)
			})
		},
	}
}

// ReportOutcome safely invokes l.Report if non-nil.
func (l UpstreamLease) ReportOutcome(outcome UpstreamOutcome) {
	if l.Report != nil {
		l.Report(outcome)
	}
}

// UpstreamPool acquires an upstream target lease for any server-side capability family.
type UpstreamPool interface {
	Acquire(ctx context.Context, req UpstreamRequest) (UpstreamLease, error)
}

// UpstreamResolver resolves the upstream target for a given chat protocol and model.
// Kept for backwards compatibility with callers that only configure chat resolution.
type UpstreamResolver interface {
	ResolveChat(ctx context.Context, protocol, model string) (UpstreamTarget, error)
}

// StaticUpstreamResolver is a simple map-based UpstreamResolver keyed by protocol.
type StaticUpstreamResolver struct {
	Targets map[string]UpstreamTarget
}

// ResolveChat looks up the upstream target by protocol.
func (s StaticUpstreamResolver) ResolveChat(_ context.Context, protocol, _ string) (UpstreamTarget, error) {
	t, ok := s.Targets[protocol]
	if !ok || strings.TrimSpace(t.URL) == "" {
		return UpstreamTarget{}, fmt.Errorf("upstream target not configured for protocol %q", protocol)
	}
	return t, nil
}

type resolverPoolAdapter struct {
	resolver UpstreamResolver
}

// ResolverAsPool adapts a legacy UpstreamResolver into an UpstreamPool.
func ResolverAsPool(r UpstreamResolver) UpstreamPool {
	return resolverPoolAdapter{resolver: r}
}

func (a resolverPoolAdapter) Acquire(ctx context.Context, req UpstreamRequest) (UpstreamLease, error) {
	if a.resolver == nil {
		return UpstreamLease{}, errors.New("upstream resolver is nil")
	}
	protocol := strings.TrimSpace(req.Protocol)
	if protocol == "" {
		protocol = string(req.Kind)
	}
	target, err := a.resolver.ResolveChat(ctx, protocol, req.Model)
	if err != nil {
		return UpstreamLease{}, err
	}
	return NewUpstreamLease(target, nil), nil
}

// StaticUpstreamPool is a map-based UpstreamPool keyed by UpstreamKind,
// with an optional OnReport hook useful for testing and observability.
type StaticUpstreamPool struct {
	Targets  map[UpstreamKind]UpstreamTarget
	OnReport func(UpstreamKind, UpstreamOutcome)
}

// Acquire returns a lease for req.Kind from s.Targets.
func (s StaticUpstreamPool) Acquire(_ context.Context, req UpstreamRequest) (UpstreamLease, error) {
	t, ok := s.Targets[req.Kind]
	if !ok {
		return UpstreamLease{}, fmt.Errorf("upstream target not configured for kind %q", req.Kind)
	}
	if req.Kind == UpstreamSearch {
		if strings.TrimSpace(t.URL) == "" && strings.TrimSpace(t.Provider) == "" {
			return UpstreamLease{}, fmt.Errorf("upstream search target not configured")
		}
	} else if strings.TrimSpace(t.URL) == "" {
		return UpstreamLease{}, fmt.Errorf("upstream target URL empty for kind %q", req.Kind)
	}
	var report func(UpstreamOutcome)
	if s.OnReport != nil {
		kind := req.Kind
		onReport := s.OnReport
		report = func(outcome UpstreamOutcome) {
			onReport(kind, outcome)
		}
	}
	return NewUpstreamLease(t, report), nil
}

func isRetryableStatus(statusCode int) bool {
	return statusCode == http.StatusTooManyRequests ||
		statusCode == http.StatusRequestTimeout ||
		statusCode >= http.StatusInternalServerError
}
