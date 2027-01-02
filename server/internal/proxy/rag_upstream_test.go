package proxy

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestEmbeddingClient_MRLDimensionsSanitizationAndPoolReporting(t *testing.T) {
	const apiKey = "sk-embed-super-secret"

	var (
		gotAuth string
		gotPath string
		gotBody map[string]any
	)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		gotPath = r.URL.Path
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &gotBody)

		switch r.URL.Path {
		case "/v1/embeddings":
			w.Header().Set("Content-Type", "application/json")
			// Intentionally return out-of-order indices to verify sorting.
			_, _ = io.WriteString(w, `{
				"model": "text-embedding-v4",
				"data": [
					{"index": 1, "embedding": [0.4, 0.5]},
					{"index": 0, "embedding": [0.1, 0.2]}
				],
				"usage": {"prompt_tokens": 12, "total_tokens": 12}
			}`)
		case "/err/v1/embeddings":
			w.WriteHeader(http.StatusTooManyRequests)
			_, _ = fmt.Fprintf(w, `{"error":"%s key=%s rate limit"}`, secretMarker, apiKey)
		case "/huge/v1/embeddings":
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(bytes.Repeat([]byte("x"), 2048))
		}
	}))
	defer srv.Close()

	// 1. Success with MRL dimensions and index ordering.
	rec := &outcomeRecorder{}
	client := NewEmbeddingClient(EmbeddingClientConfig{
		Pool: StaticUpstreamPool{
			Targets: map[UpstreamKind]UpstreamTarget{
				UpstreamEmbedding: {URL: srv.URL, APIKey: apiKey},
			},
			OnReport: rec.onReport,
		},
		DefaultModel: "text-embedding-v4",
		AllowPrivate: true,
	})

	resp, perr := client.Embed(context.Background(), EmbedRequest{
		Input:      []string{"云南农业大学", "选课指南"},
		Dimensions: 256,
	})
	if perr != nil {
		t.Fatalf("Embed failed: %+v", perr)
	}
	if gotPath != "/v1/embeddings" || gotAuth != "Bearer "+apiKey {
		t.Fatalf("unexpected request: path=%q auth=%q", gotPath, gotAuth)
	}
	if gotBody["dimensions"] != float64(256) || gotBody["model"] != "text-embedding-v4" {
		t.Fatalf("unexpected body: %+v", gotBody)
	}
	if len(resp.Vectors) != 2 || resp.Vectors[0][0] != 0.1 || resp.Vectors[1][0] != 0.4 {
		t.Fatalf("unexpected vectors: %+v", resp.Vectors)
	}
	if resp.PromptTokens != 12 || resp.TotalTokens != 12 {
		t.Fatalf("unexpected usage: %+v", resp)
	}
	outcomes := rec.snapshot()
	if len(outcomes) != 1 || outcomes[0].kind != UpstreamEmbedding || !outcomes[0].outcome.Success || outcomes[0].outcome.StatusCode != 200 {
		t.Fatalf("unexpected outcomes: %+v", outcomes)
	}

	// 2. Upstream 429 error is sanitized and reported as retryable.
	recErr := &outcomeRecorder{}
	errClient := NewEmbeddingClient(EmbeddingClientConfig{
		Pool: StaticUpstreamPool{
			Targets: map[UpstreamKind]UpstreamTarget{
				UpstreamEmbedding: {URL: srv.URL + "/err/v1", APIKey: apiKey},
			},
			OnReport: recErr.onReport,
		},
		DefaultModel: "text-embedding-v4",
		AllowPrivate: true,
	})
	_, perr = errClient.Embed(context.Background(), EmbedRequest{Input: []string{"test"}})
	if perr == nil || perr.Status != http.StatusBadGateway {
		t.Fatalf("expected 502 ProxyError, got %+v", perr)
	}
	if strings.Contains(perr.Message, secretMarker) || strings.Contains(perr.Message, apiKey) {
		t.Fatalf("embedding error leaked secret: %q", perr.Message)
	}
	errOutcomes := recErr.snapshot()
	if len(errOutcomes) != 1 || errOutcomes[0].outcome.Success || errOutcomes[0].outcome.StatusCode != 429 || !errOutcomes[0].outcome.Retryable {
		t.Fatalf("expected retryable 429 outcome, got %+v", errOutcomes)
	}

	// 3. Oversized response rejected cleanly via ReadBodyLimited.
	recHuge := &outcomeRecorder{}
	hugeClient := NewEmbeddingClient(EmbeddingClientConfig{
		Pool: StaticUpstreamPool{
			Targets: map[UpstreamKind]UpstreamTarget{
				UpstreamEmbedding: {URL: srv.URL + "/huge/v1", APIKey: apiKey},
			},
			OnReport: recHuge.onReport,
		},
		DefaultModel:     "text-embedding-v4",
		AllowPrivate:     true,
		MaxResponseBytes: 512,
	})
	if _, perr := hugeClient.Embed(context.Background(), EmbedRequest{Input: []string{"huge"}}); perr == nil || perr.Status != http.StatusBadGateway {
		t.Fatalf("expected 502 for oversized embedding response, got %+v", perr)
	}
	if got := recHuge.snapshot(); len(got) != 1 || got[0].outcome.ErrReason != "embedding_upstream_body_too_large" {
		t.Fatalf("unexpected oversize outcome: %+v", got)
	}

	// 4. SSRF protection blocks loopback when AllowPrivate=false.
	ssrfClient := NewEmbeddingClient(EmbeddingClientConfig{
		Pool: StaticUpstreamPool{
			Targets: map[UpstreamKind]UpstreamTarget{
				UpstreamEmbedding: {URL: srv.URL, APIKey: apiKey},
			},
		},
		DefaultModel: "text-embedding-v4",
		AllowPrivate: false,
	})
	if _, perr := ssrfClient.Embed(context.Background(), EmbedRequest{Input: []string{"ssrf"}}); perr == nil || perr.Status != http.StatusBadGateway {
		t.Fatalf("expected 502 when SSRF blocks loopback, got %+v", perr)
	}

	// 5. Validation errors.
	if _, perr := client.Embed(context.Background(), EmbedRequest{}); perr == nil || perr.Status != http.StatusBadRequest {
		t.Fatalf("expected 400 for empty input, got %+v", perr)
	}
}

func TestRerankClient_StandardDashScopeErrorsAndSSRF(t *testing.T) {
	const apiKey = "sk-rerank-super-secret"

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/std/v1/rerank":
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{
				"model": "bge-reranker-v2-m3",
				"results": [
					{"index": 1, "relevance_score": 0.92},
					{"index": 0, "relevance_score": 0.41}
				]
			}`)
		case "/dashscope/v1/rerank":
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{
				"output": {
					"results": [
						{"index": 0, "relevance_score": 0.88}
					]
				}
			}`)
		case "/err/v1/rerank":
			w.WriteHeader(http.StatusInternalServerError)
			_, _ = fmt.Fprintf(w, `{"error":"%s key=%s backend crash"}`, secretMarker, apiKey)
		case "/huge/v1/rerank":
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(bytes.Repeat([]byte("a"), 2048))
		case "/badidx/v1/rerank":
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{"results":[{"index":99,"relevance_score":0.5}]}`)
		case "/slow/v1/rerank":
			select {
			case <-r.Context().Done():
			case <-time.After(500 * time.Millisecond):
			}
		}
	}))
	defer srv.Close()

	// 1. Standard top-level results shape.
	recStd := &outcomeRecorder{}
	stdClient := NewRerankClient(RerankClientConfig{
		Pool: StaticUpstreamPool{
			Targets: map[UpstreamKind]UpstreamTarget{
				UpstreamRerank: {URL: srv.URL + "/std/v1", APIKey: apiKey},
			},
			OnReport: recStd.onReport,
		},
		DefaultModel: "bge-reranker-v2-m3",
		AllowPrivate: true,
	})
	resp, perr := stdClient.Rerank(context.Background(), RerankRequest{
		Query:     "教务处选课",
		Documents: []string{"食堂通知", "选课系统开放时间"},
		TopN:      2,
	})
	if perr != nil {
		t.Fatalf("standard Rerank failed: %+v", perr)
	}
	if resp.Model != "bge-reranker-v2-m3" || len(resp.Results) != 2 || resp.Results[0].Index != 1 || resp.Results[0].RelevanceScore != 0.92 {
		t.Fatalf("unexpected standard rerank response: %+v", resp)
	}
	if got := recStd.snapshot(); len(got) != 1 || got[0].kind != UpstreamRerank || !got[0].outcome.Success {
		t.Fatalf("unexpected std outcomes: %+v", got)
	}

	// 2. DashScope output.results shape.
	recDS := &outcomeRecorder{}
	dsClient := NewRerankClient(RerankClientConfig{
		Pool: StaticUpstreamPool{
			Targets: map[UpstreamKind]UpstreamTarget{
				UpstreamRerank: {URL: srv.URL + "/dashscope/v1", APIKey: apiKey},
			},
			OnReport: recDS.onReport,
		},
		DefaultModel: "gte-rerank",
		AllowPrivate: true,
	})
	respDS, perr := dsClient.Rerank(context.Background(), RerankRequest{
		Query:     "图书馆",
		Documents: []string{"图书馆开放时间"},
	})
	if perr != nil {
		t.Fatalf("DashScope Rerank failed: %+v", perr)
	}
	if respDS.Model != "gte-rerank" || len(respDS.Results) != 1 || respDS.Results[0].RelevanceScore != 0.88 {
		t.Fatalf("unexpected DashScope rerank response: %+v", respDS)
	}
	if got := recDS.snapshot(); len(got) != 1 || !got[0].outcome.Success {
		t.Fatalf("unexpected DashScope outcomes: %+v", got)
	}

	// 3. Error sanitization & retryable 500 outcome.
	recErr := &outcomeRecorder{}
	errClient := NewRerankClient(RerankClientConfig{
		Pool: StaticUpstreamPool{
			Targets: map[UpstreamKind]UpstreamTarget{
				UpstreamRerank: {URL: srv.URL + "/err/v1", APIKey: apiKey},
			},
			OnReport: recErr.onReport,
		},
		DefaultModel: "bge-reranker-v2-m3",
		AllowPrivate: true,
	})
	_, perr = errClient.Rerank(context.Background(), RerankRequest{Query: "q", Documents: []string{"d"}})
	if perr == nil || perr.Status != http.StatusBadGateway {
		t.Fatalf("expected 502, got %+v", perr)
	}
	if strings.Contains(perr.Message, secretMarker) || strings.Contains(perr.Message, apiKey) {
		t.Fatalf("rerank error leaked secret: %q", perr.Message)
	}
	if got := recErr.snapshot(); len(got) != 1 || got[0].outcome.StatusCode != 500 || !got[0].outcome.Retryable {
		t.Fatalf("unexpected 500 outcome: %+v", got)
	}

	// 4. Oversized response rejected cleanly.
	recHuge := &outcomeRecorder{}
	hugeClient := NewRerankClient(RerankClientConfig{
		Pool: StaticUpstreamPool{
			Targets: map[UpstreamKind]UpstreamTarget{
				UpstreamRerank: {URL: srv.URL + "/huge/v1", APIKey: apiKey},
			},
			OnReport: recHuge.onReport,
		},
		DefaultModel:     "bge-reranker-v2-m3",
		AllowPrivate:     true,
		MaxResponseBytes: 512,
	})
	if _, perr := hugeClient.Rerank(context.Background(), RerankRequest{Query: "q", Documents: []string{"d"}}); perr == nil || perr.Status != http.StatusBadGateway {
		t.Fatalf("expected 502 for oversized rerank body, got %+v", perr)
	}
	if got := recHuge.snapshot(); len(got) != 1 || got[0].outcome.ErrReason != "rerank_upstream_body_too_large" {
		t.Fatalf("unexpected oversize outcome: %+v", got)
	}

	// 5. Out-of-bounds index rejected cleanly.
	badIdxClient := NewRerankClient(RerankClientConfig{
		Pool: StaticUpstreamPool{
			Targets: map[UpstreamKind]UpstreamTarget{
				UpstreamRerank: {URL: srv.URL + "/badidx/v1", APIKey: apiKey},
			},
		},
		DefaultModel: "bge-reranker-v2-m3",
		AllowPrivate: true,
	})
	if _, perr := badIdxClient.Rerank(context.Background(), RerankRequest{Query: "q", Documents: []string{"only-one"}}); perr == nil || perr.Status != http.StatusBadGateway {
		t.Fatalf("expected 502 for out-of-range rerank index, got %+v", perr)
	}

	// 6. SSRF blocks loopback when AllowPrivate=false.
	ssrfClient := NewRerankClient(RerankClientConfig{
		Pool: StaticUpstreamPool{
			Targets: map[UpstreamKind]UpstreamTarget{
				UpstreamRerank: {URL: srv.URL + "/std/v1", APIKey: apiKey},
			},
		},
		DefaultModel: "bge-reranker-v2-m3",
		AllowPrivate: false,
	})
	if _, perr := ssrfClient.Rerank(context.Background(), RerankRequest{Query: "q", Documents: []string{"d"}}); perr == nil || perr.Status != http.StatusBadGateway {
		t.Fatalf("expected 502 when SSRF blocks loopback, got %+v", perr)
	}

	// 7. Timeout -> 504 + retryable outcome.
	recTimeout := &outcomeRecorder{}
	slowClient := NewRerankClient(RerankClientConfig{
		Pool: StaticUpstreamPool{
			Targets: map[UpstreamKind]UpstreamTarget{
				UpstreamRerank: {URL: srv.URL + "/slow/v1", APIKey: apiKey},
			},
			OnReport: recTimeout.onReport,
		},
		DefaultModel: "bge-reranker-v2-m3",
		Timeout:      60 * time.Millisecond,
		AllowPrivate: true,
	})
	if _, perr := slowClient.Rerank(context.Background(), RerankRequest{Query: "q", Documents: []string{"d"}}); perr == nil || perr.Status != http.StatusGatewayTimeout {
		t.Fatalf("expected 504 on rerank timeout, got %+v", perr)
	}
	if got := recTimeout.snapshot(); len(got) != 1 || got[0].outcome.StatusCode != 504 || !got[0].outcome.Retryable {
		t.Fatalf("unexpected timeout outcome: %+v", got)
	}
}
