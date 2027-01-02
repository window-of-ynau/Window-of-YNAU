package proxy

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"
)

type recordedOutcome struct {
	kind    UpstreamKind
	outcome UpstreamOutcome
}

type outcomeRecorder struct {
	mu      sync.Mutex
	records []recordedOutcome
}

func (r *outcomeRecorder) onReport(kind UpstreamKind, outcome UpstreamOutcome) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.records = append(r.records, recordedOutcome{kind: kind, outcome: outcome})
}

func (r *outcomeRecorder) snapshot() []recordedOutcome {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]recordedOutcome(nil), r.records...)
}

func TestUpstreamLease_NilSafeAndCallOnce(t *testing.T) {
	// Zero-value lease must be nil-safe.
	var zero UpstreamLease
	zero.ReportOutcome(UpstreamOutcome{Success: true})

	calls := 0
	lease := NewUpstreamLease(UpstreamTarget{URL: "https://example.com"}, func(UpstreamOutcome) {
		calls++
	})
	lease.ReportOutcome(UpstreamOutcome{Success: true})
	lease.ReportOutcome(UpstreamOutcome{Success: false})
	if calls != 1 {
		t.Fatalf("expected Report callback invoked once, got %d", calls)
	}
}

func TestChatProxy_PoolAcquireAndOutcomeReporting(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		var req struct {
			Model string `json:"model"`
		}
		_ = json.Unmarshal(body, &req)
		flusher, _ := w.(http.Flusher)

		switch req.Model {
		case "pool-429":
			w.WriteHeader(http.StatusTooManyRequests)
			_, _ = io.WriteString(w, `{"error":"rate limited"}`)
		case "pool-500":
			w.WriteHeader(http.StatusInternalServerError)
			_, _ = io.WriteString(w, `{"error":"internal"}`)
		case "pool-400":
			w.WriteHeader(http.StatusBadRequest)
			_, _ = io.WriteString(w, `{"error":"bad request"}`)
		case "pool-open-timeout":
			select {
			case <-r.Context().Done():
			case <-time.After(2 * time.Second):
			}
		case "pool-idle-timeout":
			w.Header().Set("Content-Type", "text/event-stream")
			w.WriteHeader(http.StatusOK)
			_, _ = io.WriteString(w, "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n")
			if flusher != nil {
				flusher.Flush()
			}
			select {
			case <-r.Context().Done():
			case <-time.After(2 * time.Second):
			}
		default:
			w.Header().Set("Content-Type", "text/event-stream")
			w.WriteHeader(http.StatusOK)
			_, _ = io.WriteString(w, "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n")
			_, _ = io.WriteString(w, "data: [DONE]\n\n")
		}
	}))
	defer srv.Close()

	rec := &outcomeRecorder{}
	pool := StaticUpstreamPool{
		Targets: map[UpstreamKind]UpstreamTarget{
			UpstreamChatCompletions: {
				URL:       srv.URL,
				APIKey:    "sk-pool-test",
				ChannelID: "ch-1",
			},
		},
		OnReport: rec.onReport,
	}

	p := NewChatProxy(ChatProxyConfig{
		Pool:              pool,
		AllowPrivate:      true,
		FirstEventTimeout: 100 * time.Millisecond,
		IdleTimeout:       100 * time.Millisecond,
		HeartbeatInterval: -1,
	})

	cases := []struct {
		model         string
		wantSuccess   bool
		wantStatus    int
		wantRetryable bool
		wantReason    string
		wantProxyErr  bool
	}{
		{"pool-ok", true, http.StatusOK, false, "", false},
		{"pool-429", false, http.StatusTooManyRequests, true, "upstream_http_429", true},
		{"pool-500", false, http.StatusInternalServerError, true, "upstream_http_500", true},
		{"pool-400", false, http.StatusBadRequest, false, "upstream_http_400", true},
		{"pool-open-timeout", false, http.StatusGatewayTimeout, true, "upstream_open_timeout", true},
		{"pool-idle-timeout", false, http.StatusGatewayTimeout, true, "upstream_idle_timeout", false},
	}

	for i, tc := range cases {
		t.Run(tc.model, func(t *testing.T) {
			w := httptest.NewRecorder()
			perr := p.Stream(context.Background(), w, StreamParams{
				RequestID: fmt.Sprintf("req-%d", i),
				UserID:    "u1",
				Request:   makeChatRequest(tc.model, ProtocolOpenAICompletions),
			})
			if tc.wantProxyErr && perr == nil {
				t.Fatalf("expected non-nil ProxyError")
			}
			if !tc.wantProxyErr && perr != nil {
				t.Fatalf("expected nil ProxyError, got %+v", perr)
			}
			records := rec.snapshot()
			if len(records) != i+1 {
				t.Fatalf("expected %d reported outcomes, got %d", i+1, len(records))
			}
			got := records[i]
			if got.kind != UpstreamChatCompletions {
				t.Fatalf("kind=%q, want %q", got.kind, UpstreamChatCompletions)
			}
			if got.outcome.Success != tc.wantSuccess ||
				got.outcome.StatusCode != tc.wantStatus ||
				got.outcome.Retryable != tc.wantRetryable ||
				got.outcome.ErrReason != tc.wantReason {
				t.Fatalf("outcome=%+v, want success=%v status=%d retryable=%v reason=%q",
					got.outcome, tc.wantSuccess, tc.wantStatus, tc.wantRetryable, tc.wantReason)
			}
			if got.outcome.Latency < 0 {
				t.Fatalf("expected non-negative Latency, got %v", got.outcome.Latency)
			}
			if (tc.model == "pool-open-timeout" || tc.model == "pool-idle-timeout") && got.outcome.Latency <= 0 {
				t.Fatalf("expected positive Latency for timeout case, got %v", got.outcome.Latency)
			}
		})
	}
}

func TestChatProxy_StaticUpstreamResolverBackwardsCompat(t *testing.T) {
	upstream := newMockUpstreamServer(t)
	defer upstream.Close()

	// Verify ResolverAsPool directly.
	adapted := ResolverAsPool(StaticUpstreamResolver{Targets: map[string]UpstreamTarget{
		ProtocolOpenAICompletions: {URL: upstream.URL, APIKey: "sk-compat"},
	}})
	lease, err := adapted.Acquire(context.Background(), UpstreamRequest{
		Kind:     UpstreamChatCompletions,
		Protocol: ProtocolOpenAICompletions,
		Model:    "mock-ok",
	})
	if err != nil {
		t.Fatalf("ResolverAsPool.Acquire failed: %v", err)
	}
	if lease.Target.URL != upstream.URL || lease.Target.APIKey != "sk-compat" {
		t.Fatalf("unexpected adapted target: %+v", lease.Target)
	}
	lease.ReportOutcome(UpstreamOutcome{Success: true}) // must be no-op

	// Verify ChatProxyConfig.Resolver without Pool works unchanged.
	p := NewChatProxy(ChatProxyConfig{
		Resolver: StaticUpstreamResolver{Targets: map[string]UpstreamTarget{
			ProtocolOpenAICompletions: {URL: upstream.URL, APIKey: "sk-compat"},
		}},
		AllowPrivate:      true,
		FirstEventTimeout: 2 * time.Second,
		IdleTimeout:       2 * time.Second,
		HeartbeatInterval: -1,
	})
	rec := httptest.NewRecorder()
	if perr := p.Stream(context.Background(), rec, StreamParams{
		RequestID: "req-compat",
		UserID:    "u1",
		Request:   makeChatRequest("mock-ok", ProtocolOpenAICompletions),
	}); perr != nil {
		t.Fatalf("unexpected error: %+v", perr)
	}
	events, _ := parseAllSSE(rec.Body.String())
	if len(events) < 3 || events[0].Event != "meta" || events[len(events)-1].Event != "done" {
		t.Fatalf("unexpected SSE events: %+v", events)
	}
}

func TestSearchProxy_PoolAcquireAndOutcomeReporting(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/ok/search":
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{"results":[{"title":"YNAU","url":"https://www.ynau.edu.cn","content":"云南农大"}]}`)
		case "/429/search":
			w.WriteHeader(http.StatusTooManyRequests)
			_, _ = io.WriteString(w, `{"error":"too many requests"}`)
		case "/500/search":
			w.WriteHeader(http.StatusInternalServerError)
			_, _ = io.WriteString(w, `{"error":"boom"}`)
		case "/slow/search":
			select {
			case <-r.Context().Done():
			case <-time.After(500 * time.Millisecond):
			}
		}
	}))
	defer srv.Close()

	runCase := func(name, path, targetProvider string, wantErr bool, wantStatus int, wantRetryable bool, wantReason string) {
		t.Run(name, func(t *testing.T) {
			rec := &outcomeRecorder{}
			sp := NewSearchProxy(SearchProxyConfig{
				Provider: SearchProviderMock, // overridden when target.Provider is set
				Pool: StaticUpstreamPool{
					Targets: map[UpstreamKind]UpstreamTarget{
						UpstreamSearch: {
							URL:      srv.URL + path,
							APIKey:   "tvly-pool-secret",
							Provider: targetProvider,
						},
					},
					OnReport: rec.onReport,
				},
				Timeout:      80 * time.Millisecond,
				AllowPrivate: true,
			})

			res, perr := sp.Search(context.Background(), "u1", "req-s", SearchRequest{Query: "农学"})
			if wantErr && perr == nil {
				t.Fatalf("expected error, got %+v", res)
			}
			if !wantErr && perr != nil {
				t.Fatalf("unexpected error: %+v", perr)
			}
			if !wantErr && targetProvider != "" && res.Provider != targetProvider {
				t.Fatalf("res.Provider=%q, want %q", res.Provider, targetProvider)
			}

			records := rec.snapshot()
			if len(records) != 1 {
				t.Fatalf("expected 1 reported outcome, got %d", len(records))
			}
			got := records[0]
			if got.kind != UpstreamSearch {
				t.Fatalf("kind=%q, want %q", got.kind, UpstreamSearch)
			}
			if got.outcome.Success != !wantErr ||
				got.outcome.StatusCode != wantStatus ||
				got.outcome.Retryable != wantRetryable ||
				got.outcome.ErrReason != wantReason {
				t.Fatalf("outcome=%+v, want success=%v status=%d retryable=%v reason=%q",
					got.outcome, !wantErr, wantStatus, wantRetryable, wantReason)
			}
		})
	}

	runCase("success_with_provider_override", "/ok", SearchProviderTavily, false, http.StatusOK, false, "")
	runCase("http_429_retryable", "/429", SearchProviderTavily, true, http.StatusTooManyRequests, true, "search_upstream_http_429")
	runCase("http_500_retryable", "/500", SearchProviderTavily, true, http.StatusInternalServerError, true, "search_upstream_http_500")
	runCase("timeout_retryable", "/slow", SearchProviderTavily, true, http.StatusGatewayTimeout, true, "search_upstream_timeout")
}
