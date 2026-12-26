package accounting

import (
	"context"
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/pg"
)

func TestShouldSampleDeterministicAndDistribution(t *testing.T) {
	salt := "4f3a9c1e7b2d8065af19c4e3b7d2508f6a1c9e4d3b7f2058c6a92e1d4b7f3085"

	// Edge percentages.
	if ShouldSample(salt, "u1", "t1", 0) {
		t.Fatalf("0%% must never sample")
	}
	if !ShouldSample(salt, "u1", "t1", 100) {
		t.Fatalf("100%% must always sample")
	}

	// Deterministic for same inputs.
	first := ShouldSample(salt, "user-42", "turn-99", 50)
	for i := 0; i < 10; i++ {
		if ShouldSample(salt, "user-42", "turn-99", 50) != first {
			t.Fatalf("ShouldSample must be deterministic")
		}
	}

	// Roughly uniform distribution around 10% across 10,000 turns.
	hits := 0
	const total = 10000
	for i := 0; i < total; i++ {
		if ShouldSample(salt, "user-1", fmt.Sprintf("turn-%d", i), 10) {
			hits++
		}
	}
	if hits < 800 || hits > 1200 {
		t.Fatalf("10%% sample hits = %d / %d, outside expected [800, 1200]", hits, total)
	}
}

func TestEstimateMessagesTokensCJKAndToolFields(t *testing.T) {
	// CJK weighting: 100 Chinese characters must be >= 100 tokens (1.5x -> 150), NOT 25!
	cjk := strings.Repeat("农", 100)
	cjkTokens := EstimateTextTokens(cjk)
	if cjkTokens < 120 || cjkTokens > 200 {
		t.Fatalf("EstimateTextTokens(100 CJK) = %d, want [120, 200]", cjkTokens)
	}

	// Tool metadata bypass regression: empty content + huge tool_call_id & tool_calls arguments.
	msgs := []MessageForEstimate{
		{
			Role:    "assistant",
			Content: "",
			ToolCalls: []ToolCallForEstimate{
				{
					ID:   strings.Repeat("call_id_", 100), // 800 ASCII chars -> ~200 tokens
					Type: "function",
					Function: ToolFunctionForEstimate{
						Name:      "search_kb",
						Arguments: `{"query":"` + strings.Repeat("云南农业大学选课指南", 50) + `"}`,
					},
				},
			},
		},
		{
			Role:       "tool",
			ToolCallID: strings.Repeat("tc_", 200), // 600 ASCII chars -> ~150 tokens
			Content:    "ok",
		},
	}
	est := EstimateMessagesTokens(msgs)
	if est < 900 {
		t.Fatalf("EstimateMessagesTokens with large tool metadata = %d, expected >= 900", est)
	}
}

func TestAuditWriterRateLimitBoundsAndGracefulClose(t *testing.T) {
	st := pg.NewMemoryStore()
	now := time.Date(2026, 8, 1, 0, 0, 0, 0, time.UTC)

	w := NewAuditWriter(st, AuditWriterConfig{
		QueueCapacity:    64,
		WriteTimeout:     time.Second,
		UnauthRatePerSec: 1,
		UnauthBurst:      3,
		Now:              func() time.Time { return now },
	})

	// Flood 20 unauthenticated auth failures from the same IP -> only burst (3) accepted.
	accepted := 0
	for i := 0; i < 20; i++ {
		if w.Enqueue(pg.AuditEvent{
			Action:   "auth.authenticate",
			Decision: "deny",
			Reason:   "token_invalid",
			ReqID:    fmt.Sprintf("req-%d", i),
		}, "203.0.113.5") {
			accepted++
		}
	}
	if accepted != 3 {
		t.Fatalf("accepted unauth auth failures = %d, want 3 (burst)", accepted)
	}

	// Authenticated or upstream error events are NOT throttled by the unauth auth-failure limiter.
	for i := 0; i < 5; i++ {
		if !w.Enqueue(pg.AuditEvent{
			UserID:   "user-1",
			Action:   "chat.stream",
			Decision: "error",
			Reason:   "upstream_timeout",
			ReqID:    fmt.Sprintf("chat-%d", i),
		}, "203.0.113.5") {
			t.Fatalf("authenticated chat error event %d should not be throttled", i)
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := w.Close(ctx); err != nil {
		t.Fatalf("Close: %v", err)
	}

	// Enqueue after Close must return false and never panic.
	if w.Enqueue(pg.AuditEvent{Action: "chat.stream", Decision: "allow"}, "ip") {
		t.Fatalf("Enqueue after Close must return false")
	}

	stats := w.Stats()
	if stats.Written != 8 || stats.RateLimited != 17 || stats.Dropped != 1 {
		t.Fatalf("unexpected stats: %+v", stats)
	}
	if len(st.AuditLogs()) != 8 {
		t.Fatalf("store audit log count = %d, want 8", len(st.AuditLogs()))
	}
}

func TestAuditWriterConcurrentEnqueueAndCloseRace(t *testing.T) {
	st := pg.NewMemoryStore()
	w := NewAuditWriter(st, AuditWriterConfig{QueueCapacity: 16})

	var wg sync.WaitGroup
	for g := 0; g < 8; g++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for i := 0; i < 50; i++ {
				w.Enqueue(pg.AuditEvent{
					UserID:   fmt.Sprintf("u-%d", id),
					Action:   "chat.stream",
					Decision: "allow",
				}, fmt.Sprintf("ip-%d", id))
			}
		}(g)
	}
	time.Sleep(5 * time.Millisecond)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := w.Close(ctx); err != nil {
		t.Fatalf("Close: %v", err)
	}
	wg.Wait()
}
