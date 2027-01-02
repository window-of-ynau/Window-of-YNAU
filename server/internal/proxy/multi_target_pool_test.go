package proxy

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestMultiTargetPool_SessionAffinityCooldownAndConcurrency(t *testing.T) {
	now := time.Date(2027, 1, 2, 12, 0, 0, 0, time.UTC)
	var mu sync.Mutex
	advance := func(d time.Duration) {
		mu.Lock()
		defer mu.Unlock()
		now = now.Add(d)
	}
	nowFn := func() time.Time {
		mu.Lock()
		defer mu.Unlock()
		return now
	}

	pool := &MultiTargetPool{
		Targets: map[UpstreamKind][]UpstreamTarget{
			UpstreamChatCompletions: {
				{URL: "http://gw-0:3425", APIKey: "sk-test-0", ChannelID: "gateway-0"},
				{URL: "http://gw-1:3425", APIKey: "sk-test-1", ChannelID: "gateway-1"},
			},
		},
		Now:                nowFn,
		Cooldown429:        30 * time.Second,
		CooldownErr:        10 * time.Second,
		AffinityTTL:        5 * time.Minute,
		MaxAffinityEntries: 2,
	}

	// Attempt 1 selects gateway-0; reporting success binds sess-A to gateway-0.
	l1, err := pool.Acquire(context.Background(), UpstreamRequest{
		Kind:      UpstreamChatCompletions,
		Model:     "gpt-4o",
		Attempt:   1,
		SessionID: "sess-A",
	})
	if err != nil {
		t.Fatalf("Acquire 1 failed: %v", err)
	}
	if l1.Target.ChannelID != "gateway-0" {
		t.Fatalf("first acquire = %q, want gateway-0", l1.Target.ChannelID)
	}
	l1.ReportOutcome(UpstreamOutcome{Success: true, StatusCode: 200})

	// Next request for sess-A should stick to gateway-0 even though RR would advance to gateway-1.
	l2, err := pool.Acquire(context.Background(), UpstreamRequest{
		Kind:      UpstreamChatCompletions,
		Model:     "gpt-4o",
		Attempt:   1,
		SessionID: "sess-A",
	})
	if err != nil {
		t.Fatalf("Acquire 2 failed: %v", err)
	}
	if l2.Target.ChannelID != "gateway-0" {
		t.Fatalf("sticky acquire = %q, want gateway-0", l2.Target.ChannelID)
	}

	// Reporting 429 puts gateway-0 on 30s cooldown; subsequent acquire shifts to gateway-1.
	l2.ReportOutcome(UpstreamOutcome{Success: false, StatusCode: 429, Retryable: true})

	l3, err := pool.Acquire(context.Background(), UpstreamRequest{
		Kind:      UpstreamChatCompletions,
		Model:     "gpt-4o",
		Attempt:   1,
		SessionID: "sess-A",
	})
	if err != nil {
		t.Fatalf("Acquire 3 failed: %v", err)
	}
	if l3.Target.ChannelID != "gateway-1" {
		t.Fatalf("failover acquire = %q, want gateway-1", l3.Target.ChannelID)
	}
	// Success on gateway-1 updates affinity to gateway-1.
	l3.ReportOutcome(UpstreamOutcome{Success: true, StatusCode: 200})

	// Cool down gateway-1 with a 10s error while gateway-0 still has 30s cooldown left.
	// When ALL targets are cooling down, Acquire must pick the earliest-expiring cooldown (gateway-1) without deadlocking.
	l4, err := pool.Acquire(context.Background(), UpstreamRequest{
		Kind:      UpstreamChatCompletions,
		Model:     "gpt-4o",
		Attempt:   1,
		SessionID: "sess-A",
	})
	if err != nil || l4.Target.ChannelID != "gateway-1" {
		t.Fatalf("expected gateway-1 before cooldown, got %+v err=%v", l4.Target, err)
	}
	l4.ReportOutcome(UpstreamOutcome{Success: false, StatusCode: 502, Retryable: true})

	l5, err := pool.Acquire(context.Background(), UpstreamRequest{
		Kind:      UpstreamChatCompletions,
		Model:     "gpt-4o",
		Attempt:   1,
		SessionID: "sess-B",
	})
	if err != nil {
		t.Fatalf("Acquire when all cooling failed: %v", err)
	}
	if l5.Target.ChannelID != "gateway-1" {
		t.Fatalf("expected earliest cooldown expiry gateway-1 (10s < 30s), got %q", l5.Target.ChannelID)
	}

	// Advance past 30s cooldown and verify MaxAffinityEntries eviction does not panic or exceed cap.
	advance(31 * time.Second)
	for i := 0; i < 10; i++ {
		lease, err := pool.Acquire(context.Background(), UpstreamRequest{
			Kind:      UpstreamChatCompletions,
			Model:     "gpt-4o",
			Attempt:   1,
			SessionID: fmt.Sprintf("sess-evict-%d", i),
		})
		if err != nil {
			t.Fatalf("Acquire evict %d: %v", i, err)
		}
		lease.ReportOutcome(UpstreamOutcome{Success: true, StatusCode: 200})
	}
	pool.mu.Lock()
	affLen := len(pool.affinity)
	pool.mu.Unlock()
	if affLen > 2 {
		t.Fatalf("affinity map size %d exceeded MaxAffinityEntries=2", affLen)
	}

	// Concurrent stress check.
	var wg sync.WaitGroup
	for g := 0; g < 8; g++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for j := 0; j < 25; j++ {
				lease, err := pool.Acquire(context.Background(), UpstreamRequest{
					Kind:      UpstreamChatCompletions,
					Model:     "gpt-4o",
					Attempt:   (j % 2) + 1,
					SessionID: fmt.Sprintf("conc-%d", id),
				})
				if err != nil {
					t.Errorf("concurrent Acquire error: %v", err)
					return
				}
				lease.ReportOutcome(UpstreamOutcome{Success: j%3 != 0, StatusCode: 502, Retryable: j%3 == 0})
			}
		}(g)
	}
	wg.Wait()
}

func TestChatProxy_GatewayHeadersAndDirectMode(t *testing.T) {
	type capturedHeaders struct {
		ua        string
		session   string
		requestID string
	}
	var got capturedHeaders
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got = capturedHeaders{
			ua:        r.Header.Get("User-Agent"),
			session:   r.Header.Get("X-Magpie-Session"),
			requestID: r.Header.Get("X-Request-ID"),
		}
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n")
		_, _ = io.WriteString(w, "data: [DONE]\n\n")
	}))
	defer srv.Close()

	// 1. Gateway mode sends sanitized User-Agent, X-Magpie-Session, and X-Request-ID.
	gwProxy := NewChatProxy(ChatProxyConfig{
		Pool: StaticUpstreamPool{
			Targets: map[UpstreamKind]UpstreamTarget{
				UpstreamChatCompletions: {URL: srv.URL, APIKey: "sk-test-gw"},
			},
		},
		UserAgent:         " Yunong-Server/2.0.0\r\n ",
		SendSessionHeader: true,
		AllowPrivate:      true,
		HeartbeatInterval: -1,
	})
	rec := httptest.NewRecorder()
	req := makeChatRequest("gpt-4o", ProtocolOpenAICompletions)
	req.SessionID = "sess-123\r\n"
	if perr := gwProxy.Stream(context.Background(), rec, StreamParams{
		RequestID: "req-456\n",
		UserID:    "u1",
		Request:   req,
	}); perr != nil {
		t.Fatalf("gateway Stream failed: %+v", perr)
	}
	if got.ua != "Yunong-Server/2.0.0" || got.session != "sess-123" || got.requestID != "req-456" {
		t.Fatalf("unexpected gateway headers: %+v", got)
	}

	// 2. Direct mode does NOT send X-Magpie-Session, X-Request-ID, or custom User-Agent.
	directProxy := NewChatProxy(ChatProxyConfig{
		Pool: StaticUpstreamPool{
			Targets: map[UpstreamKind]UpstreamTarget{
				UpstreamChatCompletions: {URL: srv.URL, APIKey: "sk-test-direct"},
			},
		},
		SendSessionHeader: false,
		AllowPrivate:      true,
		HeartbeatInterval: -1,
	})
	rec2 := httptest.NewRecorder()
	req2 := makeChatRequest("gpt-4o", ProtocolOpenAICompletions)
	req2.SessionID = "sess-direct"
	if perr := directProxy.Stream(context.Background(), rec2, StreamParams{
		RequestID: "req-direct",
		UserID:    "u1",
		Request:   req2,
	}); perr != nil {
		t.Fatalf("direct Stream failed: %+v", perr)
	}
	if got.session != "" || got.requestID != "" || strings.HasPrefix(got.ua, "Yunong-Server") {
		t.Fatalf("direct mode leaked gateway headers: %+v", got)
	}
}

func TestChatProxy_PreHeaderFailoverAndAttribution(t *testing.T) {
	for _, failStatus := range []int{http.StatusTooManyRequests, http.StatusBadGateway} {
		t.Run(fmt.Sprintf("failover_on_%d", failStatus), func(t *testing.T) {
			srvFail := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("X-Magpie-Provider", "failing-provider")
				w.Header().Set("X-Magpie-Model", "failing-model")
				w.WriteHeader(failStatus)
				_, _ = io.WriteString(w, `{"error":"overloaded"}`)
			}))
			defer srvFail.Close()

			srvOK := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "text/event-stream")
				w.Header().Set("X-Magpie-Provider", "deepseek")
				w.Header().Set("X-Magpie-Model", "deepseek-chat-v3")
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, "data: {\"choices\":[{\"delta\":{\"content\":\"recovered\"}}]}\n\n")
				_, _ = io.WriteString(w, "data: [DONE]\n\n")
			}))
			defer srvOK.Close()

			var (
				mu       sync.Mutex
				reports  []UpstreamOutcome
				channels []string
			)
			pool := &MultiTargetPool{
				Targets: map[UpstreamKind][]UpstreamTarget{
					UpstreamChatCompletions: {
						{URL: srvFail.URL, APIKey: "sk-test-0", ChannelID: "gateway-0"},
						{URL: srvOK.URL, APIKey: "sk-test-1", ChannelID: "gateway-1"},
					},
				},
				OnReport: func(_ UpstreamKind, target UpstreamTarget, outcome UpstreamOutcome) {
					mu.Lock()
					defer mu.Unlock()
					channels = append(channels, target.ChannelID)
					reports = append(reports, outcome)
				},
			}

			p := NewChatProxy(ChatProxyConfig{
				Pool:              pool,
				UserAgent:         "Yunong-Server/2.0.0",
				SendSessionHeader: true,
				MaxAttempts:       2,
				AllowPrivate:      true,
				HeartbeatInterval: -1,
			})

			rec := httptest.NewRecorder()
			if perr := p.Stream(context.Background(), rec, StreamParams{
				RequestID: "req-failover",
				UserID:    "u1",
				Request:   makeChatRequest("deepseek-chat", ProtocolOpenAICompletions),
			}); perr != nil {
				t.Fatalf("expected failover success, got %+v", perr)
			}

			// Client response must contain recovered SSE and NEVER expose internal attribution headers/values.
			if rec.Header().Get("X-Magpie-Provider") != "" || rec.Header().Get("X-Magpie-Model") != "" {
				t.Fatalf("client response leaked internal X-Magpie headers: %+v", rec.Header())
			}
			body := rec.Body.String()
			if strings.Contains(body, "deepseek-chat-v3") || strings.Contains(body, "failing-provider") {
				t.Fatalf("client SSE body leaked internal served provider/model: %s", body)
			}
			events, _ := parseAllSSE(body)
			if len(events) < 3 || events[0].Event != "meta" || events[len(events)-1].Event != "done" {
				t.Fatalf("unexpected SSE events after failover: %+v", events)
			}

			mu.Lock()
			defer mu.Unlock()
			if len(reports) != 2 {
				t.Fatalf("expected 2 outcome reports, got %d (%+v)", len(reports), reports)
			}
			if channels[0] != "gateway-0" || reports[0].Success || reports[0].StatusCode != failStatus || !reports[0].Retryable {
				t.Fatalf("unexpected first attempt report: ch=%q outcome=%+v", channels[0], reports[0])
			}
			if channels[1] != "gateway-1" || !reports[1].Success || reports[1].ServedProvider != "deepseek" || reports[1].ServedModel != "deepseek-chat-v3" {
				t.Fatalf("unexpected second attempt report: ch=%q outcome=%+v", channels[1], reports[1])
			}
		})
	}
}

func TestChatProxy_MidStreamErrorAfterMetaNeverRetries(t *testing.T) {
	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		w.Header().Set("Content-Type", "text/event-stream")
		w.Header().Set("X-Magpie-Provider", "openai")
		w.Header().Set("X-Magpie-Model", "gpt-4o-internal")
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n")
		_, _ = io.WriteString(w, "data: {\"error\":{\"message\":\"upstream crash\"}}\n\n")
	}))
	defer srv.Close()

	srvBackup := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(100)
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, "data: [DONE]\n\n")
	}))
	defer srvBackup.Close()

	var (
		mu      sync.Mutex
		reports []UpstreamOutcome
	)
	pool := &MultiTargetPool{
		Targets: map[UpstreamKind][]UpstreamTarget{
			UpstreamChatCompletions: {
				{URL: srv.URL, APIKey: "sk-test-0", ChannelID: "gateway-0"},
				{URL: srvBackup.URL, APIKey: "sk-test-1", ChannelID: "gateway-1"},
			},
		},
		OnReport: func(_ UpstreamKind, _ UpstreamTarget, outcome UpstreamOutcome) {
			mu.Lock()
			defer mu.Unlock()
			reports = append(reports, outcome)
		},
	}

	p := NewChatProxy(ChatProxyConfig{
		Pool:              pool,
		MaxAttempts:       3,
		AllowPrivate:      true,
		HeartbeatInterval: -1,
	})
	rec := httptest.NewRecorder()
	if perr := p.Stream(context.Background(), rec, StreamParams{
		RequestID: "req-mid-err",
		UserID:    "u1",
		Request:   makeChatRequest("gpt-4o", ProtocolOpenAICompletions),
	}); perr != nil {
		t.Fatalf("expected nil ProxyError after meta written, got %+v", perr)
	}

	if got := hits.Load(); got != 1 {
		t.Fatalf("expected exactly 1 upstream hit (never retry after SSE meta), got %d", got)
	}
	events, _ := parseAllSSE(rec.Body.String())
	if len(events) < 3 || events[0].Event != "meta" || events[len(events)-1].Event != "error" {
		t.Fatalf("expected meta -> delta -> error SSE sequence, got %+v", events)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(reports) != 1 || reports[0].ServedProvider != "openai" || reports[0].ServedModel != "gpt-4o-internal" {
		t.Fatalf("unexpected mid-stream outcome report: %+v", reports)
	}
}

func TestNonChatClients_FailoverOn429And503(t *testing.T) {
	// SearchProxy failover: gateway-0 returns 429, gateway-1 returns 200.
	t.Run("search_failover", func(t *testing.T) {
		var uaSeen string
		srvFail := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusTooManyRequests)
		}))
		defer srvFail.Close()
		srvOK := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			uaSeen = r.Header.Get("User-Agent")
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("X-Magpie-Provider", "tavily-gw")
			_, _ = io.WriteString(w, `{"results":[{"title":"OK","url":"https://www.ynau.edu.cn","content":"ok"}]}`)
		}))
		defer srvOK.Close()

		var outcomes []UpstreamOutcome
		pool := &MultiTargetPool{
			Targets: map[UpstreamKind][]UpstreamTarget{
				UpstreamSearch: {
					{URL: srvFail.URL, APIKey: "sk-test-0", Provider: SearchProviderTavily, ChannelID: "gateway-0"},
					{URL: srvOK.URL, APIKey: "sk-test-1", Provider: SearchProviderTavily, ChannelID: "gateway-1"},
				},
			},
			OnReport: func(_ UpstreamKind, _ UpstreamTarget, outcome UpstreamOutcome) {
				outcomes = append(outcomes, outcome)
			},
		}
		sp := NewSearchProxy(SearchProxyConfig{
			Pool:         pool,
			Provider:     SearchProviderTavily,
			UserAgent:    "Yunong-Server/2.0.0",
			MaxAttempts:  2,
			AllowPrivate: true,
		})
		res, perr := sp.Search(context.Background(), "u1", "req-s1", SearchRequest{Query: "ynau"})
		if perr != nil || len(res.Results) != 1 || uaSeen != "Yunong-Server/2.0.0" {
			t.Fatalf("search failover mismatch: res=%+v perr=%+v ua=%q", res, perr, uaSeen)
		}
		if len(outcomes) != 2 || outcomes[0].StatusCode != 429 || !outcomes[1].Success || outcomes[1].ServedProvider != "tavily-gw" {
			t.Fatalf("unexpected search outcomes: %+v", outcomes)
		}
	})

	// EmbeddingClient failover: gateway-0 returns 503, gateway-1 returns 200.
	t.Run("embedding_failover", func(t *testing.T) {
		srvFail := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusServiceUnavailable)
		}))
		defer srvFail.Close()
		srvOK := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("X-Magpie-Provider", "qwen")
			w.Header().Set("X-Magpie-Model", "text-embedding-v4")
			_, _ = io.WriteString(w, `{"model":"text-embedding-v4","data":[{"index":0,"embedding":[0.25,0.75]}]}`)
		}))
		defer srvOK.Close()

		var outcomes []UpstreamOutcome
		pool := &MultiTargetPool{
			Targets: map[UpstreamKind][]UpstreamTarget{
				UpstreamEmbedding: {
					{URL: srvFail.URL + "/v1", APIKey: "sk-test-0", ChannelID: "gateway-0"},
					{URL: srvOK.URL + "/v1", APIKey: "sk-test-1", ChannelID: "gateway-1"},
				},
			},
			OnReport: func(_ UpstreamKind, _ UpstreamTarget, outcome UpstreamOutcome) {
				outcomes = append(outcomes, outcome)
			},
		}
		ec := NewEmbeddingClient(EmbeddingClientConfig{
			Pool:         pool,
			DefaultModel: "text-embedding-v4",
			UserAgent:    "Yunong-Server/2.0.0",
			MaxAttempts:  2,
			AllowPrivate: true,
		})
		res, perr := ec.Embed(context.Background(), EmbedRequest{Input: []string{"hello"}})
		if perr != nil || len(res.Vectors) != 1 {
			t.Fatalf("embedding failover failed: res=%+v perr=%+v", res, perr)
		}
		if len(outcomes) != 2 || outcomes[0].StatusCode != 503 || !outcomes[1].Success || outcomes[1].ServedModel != "text-embedding-v4" {
			t.Fatalf("unexpected embedding outcomes: %+v", outcomes)
		}
	})

	// RerankClient failover: gateway-0 returns 429, gateway-1 returns 200.
	t.Run("rerank_failover", func(t *testing.T) {
		srvFail := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusTooManyRequests)
		}))
		defer srvFail.Close()
		srvOK := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("X-Magpie-Provider", "bailian")
			w.Header().Set("X-Magpie-Model", "bge-reranker-v2-m3")
			_, _ = io.WriteString(w, `{"results":[{"index":0,"relevance_score":0.95}]}`)
		}))
		defer srvOK.Close()

		var outcomes []UpstreamOutcome
		pool := &MultiTargetPool{
			Targets: map[UpstreamKind][]UpstreamTarget{
				UpstreamRerank: {
					{URL: srvFail.URL + "/v1", APIKey: "sk-test-0", ChannelID: "gateway-0"},
					{URL: srvOK.URL + "/v1", APIKey: "sk-test-1", ChannelID: "gateway-1"},
				},
			},
			OnReport: func(_ UpstreamKind, _ UpstreamTarget, outcome UpstreamOutcome) {
				outcomes = append(outcomes, outcome)
			},
		}
		rc := NewRerankClient(RerankClientConfig{
			Pool:         pool,
			DefaultModel: "bge-reranker-v2-m3",
			UserAgent:    "Yunong-Server/2.0.0",
			MaxAttempts:  2,
			AllowPrivate: true,
		})
		res, perr := rc.Rerank(context.Background(), RerankRequest{Query: "q", Documents: []string{"doc"}})
		if perr != nil || len(res.Results) != 1 {
			t.Fatalf("rerank failover failed: res=%+v perr=%+v", res, perr)
		}
		if len(outcomes) != 2 || outcomes[0].StatusCode != 429 || !outcomes[1].Success || outcomes[1].ServedProvider != "bailian" {
			t.Fatalf("unexpected rerank outcomes: %+v", outcomes)
		}
	})
}
