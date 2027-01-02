package httpapi_test

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/config"
	"github.com/window-of-ynau/yunong/server/internal/proxy"
)

// TestChatStreamBackToBackNoSpuriousGate429 verifies issue #123:
// firing 60 back-to-back /api/v1/chat/stream requests immediately upon reading
// `event: done` must never race into spurious 429 user_in_flight responses.
func TestChatStreamBackToBackNoSpuriousGate429(t *testing.T) {
	mockUp := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
		w.WriteHeader(http.StatusOK)
		_, _ = fmt.Fprint(w, "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n")
		_, _ = fmt.Fprint(w, "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":8,\"completion_tokens\":2}}\n\n")
		_, _ = fmt.Fprint(w, "data: [DONE]\n\n")
		if f, ok := w.(http.Flusher); ok {
			f.Flush()
		}
	}))
	defer mockUp.Close()

	h, _, _, cleanup := newTestHarness(t, mockUp.URL, func(cfg *config.Config) {
		cfg.InviteRequired = false
		cfg.EntitlementRequired = false
	})
	defer cleanup()

	srv := httptest.NewServer(h)
	defer srv.Close()

	_, accessTok := registerAndRedeem(t, h, "rapid-bench@ynau.edu.cn")

	client := &http.Client{Timeout: 5 * time.Second}
	for i := 0; i < 60; i++ {
		payload := map[string]any{
			"session_id": "bench",
			"turn_id":    fmt.Sprintf("bench-%03d", i),
			"round":      1,
			"model":      "mock-ok",
			"protocol":   "openai_completions",
			"messages":   []map[string]any{{"role": "user", "content": "ping"}},
		}
		raw, _ := json.Marshal(payload)
		req, err := http.NewRequest(http.MethodPost, srv.URL+"/api/v1/chat/stream", bytes.NewReader(raw))
		if err != nil {
			t.Fatalf("case %d build req: %v", i, err)
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Authorization", "Bearer "+accessTok)

		resp, err := client.Do(req)
		if err != nil {
			t.Fatalf("case %d do req: %v", i, err)
		}
		if resp.StatusCode != http.StatusOK {
			_ = resp.Body.Close()
			t.Fatalf("case %d expected 200 OK, got %d (spurious gate race)", i, resp.StatusCode)
		}
		sawDone := false
		sc := bufio.NewScanner(resp.Body)
		for sc.Scan() {
			if strings.TrimSpace(sc.Text()) == "event: done" {
				sawDone = true
				break
			}
		}
		_ = resp.Body.Close()
		if !sawDone {
			t.Fatalf("case %d did not receive event: done", i)
		}
	}
}

// TestChatProxyReleasesBeforeDoneAfterUsage verifies the exact ordering invariant:
// UsageSink.RecordUsage -> OnBeforeTerminal -> `event: done` flush.
func TestChatProxyReleasesBeforeDoneAfterUsage(t *testing.T) {
	mockUp := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
		w.WriteHeader(http.StatusOK)
		_, _ = fmt.Fprint(w, "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n")
		_, _ = fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer mockUp.Close()

	var order []string
	cp := proxy.NewChatProxy(proxy.ChatProxyConfig{
		Resolver: proxy.StaticUpstreamResolver{
			Targets: map[string]proxy.UpstreamTarget{
				"openai_completions": {URL: mockUp.URL, APIKey: "sk-test-mock-00000000000000000000"},
			},
		},
		AllowPrivate:      true,
		FirstEventTimeout: 5 * time.Second,
		IdleTimeout:       5 * time.Second,
		HeartbeatInterval: 30 * time.Second,
		UsageSink: proxy.UsageSinkFunc(func(_ context.Context, _ proxy.UsageReport) {
			order = append(order, "usage")
		}),
	})

	rec := httptest.NewRecorder()
	perr := cp.Stream(context.Background(), rec, proxy.StreamParams{
		RequestID: "req-order",
		UserID:    "u-order",
		Request: proxy.ChatRequest{
			SessionID: "s1",
			TurnID:    "t1",
			Round:     1,
			Model:     "mock-ok",
			Protocol:  "openai_completions",
			Messages:  []json.RawMessage{json.RawMessage(`{"role":"user","content":"hi"}`)},
		},
		OnBeforeTerminal: func() {
			if strings.Contains(rec.Body.String(), "event: done") {
				t.Errorf("OnBeforeTerminal ran AFTER event: done was written")
			}
			order = append(order, "release")
		},
	})
	if perr != nil {
		t.Fatalf("unexpected proxy error: %+v", perr)
	}
	if !strings.Contains(rec.Body.String(), "event: done") {
		t.Fatalf("missing event: done in SSE body")
	}
	if len(order) != 2 || order[0] != "usage" || order[1] != "release" {
		t.Fatalf("expected [usage release], got %v", order)
	}
}
