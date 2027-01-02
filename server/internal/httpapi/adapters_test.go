package httpapi

import (
	"context"
	"testing"

	"github.com/window-of-ynau/yunong/server/internal/config"
	"github.com/window-of-ynau/yunong/server/internal/pg"
	"github.com/window-of-ynau/yunong/server/internal/proxy"
)

func TestConfigUpstreamPool_AllSevenKinds(t *testing.T) {
	cfg := config.Config{
		UpstreamBaseURL:        "https://base.example",
		UpstreamAPIKey:         "sk-base",
		UpstreamCompletionsURL: "https://comp.example",
		UpstreamResponsesURL:   "https://resp.example",
		UpstreamMessagesURL:    "https://ant.example",
		UpstreamMessagesKey:    "sk-ant",
		UpstreamGeminiURL:      "https://gemini.example",
		UpstreamGeminiKey:      "AIza-gem",
		SearchProvider:         "tavily",
		SearchUpstreamURL:      "https://tavily.example",
		SearchUpstreamKey:      "tvly-key",
		UpstreamEmbeddingURL:   "https://embed.example/v1",
		UpstreamEmbeddingKey:   "sk-emb",
		UpstreamEmbeddingModel: "text-embedding-v4",
		UpstreamRerankURL:      "https://rerank.example/v1",
		UpstreamRerankKey:      "sk-rr",
		UpstreamRerankModel:    "bge-reranker-v2-m3",
	}
	pool := &ConfigUpstreamPool{Config: cfg}

	cases := []struct {
		kind         proxy.UpstreamKind
		wantURL      string
		wantKey      string
		wantProvider string
		wantModel    string
	}{
		{proxy.UpstreamChatCompletions, "https://comp.example", "sk-base", "", ""},
		{proxy.UpstreamChatResponses, "https://resp.example", "sk-base", "", ""},
		{proxy.UpstreamAnthropicMessages, "https://ant.example", "sk-ant", "", ""},
		{proxy.UpstreamGeminiGenerate, "https://gemini.example", "AIza-gem", "", ""},
		{proxy.UpstreamSearch, "https://tavily.example", "tvly-key", "tavily", ""},
		{proxy.UpstreamEmbedding, "https://embed.example/v1", "sk-emb", "", "text-embedding-v4"},
		{proxy.UpstreamRerank, "https://rerank.example/v1", "sk-rr", "", "bge-reranker-v2-m3"},
	}

	for _, tc := range cases {
		lease, err := pool.Acquire(context.Background(), proxy.UpstreamRequest{Kind: tc.kind})
		if err != nil {
			t.Fatalf("Acquire(%q) failed: %v", tc.kind, err)
		}
		if lease.Target.URL != tc.wantURL ||
			lease.Target.APIKey != tc.wantKey ||
			lease.Target.Provider != tc.wantProvider ||
			lease.Target.UpstreamModel != tc.wantModel {
			t.Fatalf("Acquire(%q) target = %+v", tc.kind, lease.Target)
		}
	}
}

func TestNewDefaultDependencies_WiresOptionalEmbedderAndReranker(t *testing.T) {
	store := pg.NewMemoryStore()
	cfg, err := config.LoadFromEnv(func(k string) string {
		switch k {
		case "UPSTREAM_EMBEDDING_URL":
			return "https://embed.example/v1"
		case "UPSTREAM_RERANK_URL":
			return "https://rerank.example/v1"
		default:
			return ""
		}
	})
	if err != nil {
		t.Fatalf("LoadFromEnv: %v", err)
	}
	deps, cleanup, err := NewDefaultDependencies(cfg, store, nil)
	if err != nil {
		t.Fatalf("NewDefaultDependencies: %v", err)
	}
	defer func() { _ = cleanup(context.Background()) }()

	if deps.Embedder == nil {
		t.Fatal("expected Embedder to be initialized when UPSTREAM_EMBEDDING_URL is set")
	}
	if deps.Reranker == nil {
		t.Fatal("expected Reranker to be initialized when UPSTREAM_RERANK_URL is set")
	}
}

func TestConfigUpstreamPool_GatewayFallbackAndOverridePrecedence(t *testing.T) {
	cfg, err := config.LoadFromEnv(func(k string) string {
		switch k {
		case "UPSTREAM_GATEWAY_URL":
			return "http://magpie-0:3425, http://magpie-1:3425"
		case "UPSTREAM_GATEWAY_KEY":
			return "sk-test-gateway"
		case "UPSTREAM_COMPLETIONS_URL":
			return "https://direct-comp.example"
		case "UPSTREAM_COMPLETIONS_KEY":
			return "sk-test-comp"
		case "UPSTREAM_EMBEDDING_MODEL":
			return "text-embedding-v4"
		case "UPSTREAM_RERANK_MODEL":
			return "bge-reranker-v2-m3"
		default:
			return ""
		}
	})
	if err != nil {
		t.Fatalf("LoadFromEnv: %v", err)
	}

	pool := NewConfigUpstreamPool(cfg)

	// Override takes precedence over gateway.
	compLease, err := pool.Acquire(context.Background(), proxy.UpstreamRequest{Kind: proxy.UpstreamChatCompletions, Attempt: 1})
	if err != nil {
		t.Fatalf("Acquire completions: %v", err)
	}
	if compLease.Target.URL != "https://direct-comp.example" || compLease.Target.APIKey != "sk-test-comp" {
		t.Fatalf("expected direct completions override, got %+v", compLease.Target)
	}

	// Capabilities without dedicated override route to gateway-0 and gateway-1.
	resp1, err := pool.Acquire(context.Background(), proxy.UpstreamRequest{Kind: proxy.UpstreamChatResponses, Attempt: 1, SessionID: "s1"})
	if err != nil {
		t.Fatalf("Acquire responses 1: %v", err)
	}
	if resp1.Target.URL != "http://magpie-0:3425" || resp1.Target.ChannelID != "gateway-0" || resp1.Target.APIKey != "sk-test-gateway" {
		t.Fatalf("unexpected responses gateway-0 target: %+v", resp1.Target)
	}
	resp1.ReportOutcome(proxy.UpstreamOutcome{Success: false, StatusCode: 429, Retryable: true})

	resp2, err := pool.Acquire(context.Background(), proxy.UpstreamRequest{Kind: proxy.UpstreamChatResponses, Attempt: 2, SessionID: "s1"})
	if err != nil {
		t.Fatalf("Acquire responses 2: %v", err)
	}
	if resp2.Target.URL != "http://magpie-1:3425" || resp2.Target.ChannelID != "gateway-1" {
		t.Fatalf("expected failover to gateway-1, got %+v", resp2.Target)
	}

	// Embedding & Rerank also resolve via gateway when dedicated URLs are unset.
	embLease, err := pool.Acquire(context.Background(), proxy.UpstreamRequest{Kind: proxy.UpstreamEmbedding, Attempt: 1})
	if err != nil || embLease.Target.URL != "http://magpie-0:3425" || embLease.Target.UpstreamModel != "text-embedding-v4" {
		t.Fatalf("unexpected embedding gateway target: %+v err=%v", embLease.Target, err)
	}
	rrLease, err := pool.Acquire(context.Background(), proxy.UpstreamRequest{Kind: proxy.UpstreamRerank, Attempt: 1})
	if err != nil || rrLease.Target.URL != "http://magpie-0:3425" || rrLease.Target.UpstreamModel != "bge-reranker-v2-m3" {
		t.Fatalf("unexpected rerank gateway target: %+v err=%v", rrLease.Target, err)
	}

	// NewDefaultDependencies initializes Embedder and Reranker when UPSTREAM_GATEWAY_URL is set.
	deps, cleanup, err := NewDefaultDependencies(cfg, pg.NewMemoryStore(), nil)
	if err != nil {
		t.Fatalf("NewDefaultDependencies: %v", err)
	}
	defer func() { _ = cleanup(context.Background()) }()
	if deps.Embedder == nil || deps.Reranker == nil {
		t.Fatalf("expected Embedder and Reranker initialized via gateway URL")
	}
}
