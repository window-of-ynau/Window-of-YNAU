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
