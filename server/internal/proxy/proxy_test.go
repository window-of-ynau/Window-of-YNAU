package proxy

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

const secretMarker = "UPSTREAM_SECRET_MARKER_E2E"

type parsedSSE struct {
	Event string
	Data  string
}

func parseAllSSE(raw string) (events []parsedSSE, keepalives int) {
	normalized := strings.ReplaceAll(raw, "\r\n", "\n")
	for _, block := range strings.Split(normalized, "\n\n") {
		if strings.TrimSpace(block) == "" {
			continue
		}
		var (
			evName string
			data   []string
		)
		for _, line := range strings.Split(block, "\n") {
			if strings.HasPrefix(line, ":") {
				if strings.Contains(line, "keepalive") {
					keepalives++
				}
				continue
			}
			if strings.HasPrefix(line, "event: ") {
				evName = strings.TrimPrefix(line, "event: ")
			} else if strings.HasPrefix(line, "data: ") {
				data = append(data, strings.TrimPrefix(line, "data: "))
			}
		}
		if evName != "" || len(data) > 0 {
			events = append(events, parsedSSE{
				Event: evName,
				Data:  strings.Join(data, "\n"),
			})
		}
	}
	return events, keepalives
}

type recordingSinks struct {
	mu     sync.Mutex
	usages []UsageReport
	audits []AuditEvent
}

func (r *recordingSinks) RecordUsage(_ context.Context, report UsageReport) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.usages = append(r.usages, report)
}

func (r *recordingSinks) RecordAudit(_ context.Context, ev AuditEvent) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.audits = append(r.audits, ev)
}

func (r *recordingSinks) snapshot() ([]UsageReport, []AuditEvent) {
	r.mu.Lock()
	defer r.mu.Unlock()
	u := append([]UsageReport(nil), r.usages...)
	a := append([]AuditEvent(nil), r.audits...)
	return u, a
}

// newMockUpstreamServer reproduces all 6 scenarios from scripts/mock-upstream/mock_upstream.py
// plus additional mid-stream stall and multi-protocol scenarios.
func newMockUpstreamServer(t *testing.T) *httptest.Server {
	t.Helper()
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		var req struct {
			Model string `json:"model"`
		}
		_ = json.Unmarshal(body, &req)

		flusher, _ := w.(http.Flusher)

		switch req.Model {
		case "mock-500":
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusInternalServerError)
			_, _ = fmt.Fprintf(w, `{"error":{"message":"%s internal-server-error org-abc123","type":"server_error"}}`, secretMarker)
			return

		case "mock-html":
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			w.WriteHeader(http.StatusOK)
			_, _ = fmt.Fprintf(w, `<html><head><title>统一身份认证</title></head><body>%s 请先登录</body></html>`, secretMarker)
			return

		case "mock-hang":
			// Block without sending headers until client cancels.
			select {
			case <-r.Context().Done():
			case <-time.After(5 * time.Second):
			}
			return

		case "mock-silent":
			w.Header().Set("Content-Type", "text/event-stream")
			w.WriteHeader(http.StatusOK)
			if flusher != nil {
				flusher.Flush()
			}
			select {
			case <-r.Context().Done():
			case <-time.After(5 * time.Second):
			}
			return

		case "mock-stall-after-first":
			w.Header().Set("Content-Type", "text/event-stream")
			w.WriteHeader(http.StatusOK)
			_, _ = io.WriteString(w, "data: {\"id\":\"c1\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"开始\"}}]}\n\n")
			if flusher != nil {
				flusher.Flush()
			}
			select {
			case <-r.Context().Done():
			case <-time.After(5 * time.Second):
			}
			return

		case "mock-stream-error":
			w.Header().Set("Content-Type", "text/event-stream")
			w.WriteHeader(http.StatusOK)
			frames := []string{
				`{"id":"c1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"先吐一点"}}]}`,
				fmt.Sprintf(`{"error":{"message":"%s daily-quota-exceeded org-abc123 http://10.9.9.9/internal","type":"insufficient_quota","code":"insufficient_quota"}}`, secretMarker),
				`[DONE]`,
			}
			for _, f := range frames {
				_, _ = fmt.Fprintf(w, "data: %s\n\n", f)
				if flusher != nil {
					flusher.Flush()
				}
			}
			return

		case "mock-tool-call":
			w.Header().Set("Content-Type", "text/event-stream")
			w.WriteHeader(http.StatusOK)
			frames := []string{
				`{"id":"c1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"get_courses","arguments":"{\"week\":"}}]}}]}`,
				`{"id":"c1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"3}"}}]}}]}`,
				`{"id":"c1","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":20,"completion_tokens":9}}`,
				`[DONE]`,
			}
			for _, f := range frames {
				_, _ = fmt.Fprintf(w, "data: %s\n\n", f)
				if flusher != nil {
					flusher.Flush()
				}
			}
			return

		case "mock-responses":
			w.Header().Set("Content-Type", "text/event-stream")
			w.WriteHeader(http.StatusOK)
			frames := []struct{ ev, data string }{
				{"response.output_text.delta", `{"type":"response.output_text.delta","delta":"Responses "}`},
				{"response.output_text.delta", `{"type":"response.output_text.delta","delta":"OK"}`},
				{"response.output_item.added", `{"type":"response.output_item.added","output_index":1,"item":{"type":"function_call","id":"fc_1","call_id":"call_resp_1","name":"lookup"}}`},
				{"response.function_call_arguments.delta", `{"type":"response.function_call_arguments.delta","output_index":1,"delta":"{\"q\":\"ynau\"}"}`},
				{"response.function_call_arguments.done", `{"type":"response.function_call_arguments.done","output_index":1,"arguments":"{\"q\":\"ynau\"}"}`},
				{"response.completed", `{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":15,"output_tokens":8}}}`},
			}
			for _, f := range frames {
				_, _ = fmt.Fprintf(w, "event: %s\ndata: %s\n\n", f.ev, f.data)
				if flusher != nil {
					flusher.Flush()
				}
			}
			return

		case "mock-anthropic":
			w.Header().Set("Content-Type", "text/event-stream")
			w.WriteHeader(http.StatusOK)
			frames := []struct{ ev, data string }{
				{"message_start", `{"type":"message_start","message":{"usage":{"input_tokens":33,"output_tokens":1}}}`},
				{"content_block_start", `{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}`},
				{"content_block_delta", `{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Claude "}}`},
				{"content_block_delta", `{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hello"}}`},
				{"content_block_stop", `{"type":"content_block_stop","index":0}`},
				{"content_block_start", `{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"search_kb"}}`},
				{"content_block_delta", `{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"topic\":\"农学\"}"}}`},
				{"content_block_stop", `{"type":"content_block_stop","index":1}`},
				{"message_delta", `{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":19}}`},
				{"message_stop", `{"type":"message_stop"}`},
			}
			for _, f := range frames {
				_, _ = fmt.Fprintf(w, "event: %s\ndata: %s\n\n", f.ev, f.data)
				if flusher != nil {
					flusher.Flush()
				}
			}
			return

		default: // mock-ok
			w.Header().Set("Content-Type", "text/event-stream")
			w.Header().Set("Cache-Control", "no-cache")
			w.WriteHeader(http.StatusOK)
			frames := []string{
				`{"id":"c1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"role":"assistant","content":""}}]}`,
				`{"id":"c1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"你好"}}]}`,
				`{"id":"c1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"，同学"}}]}`,
				`{"id":"c1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":11,"completion_tokens":7}}`,
				`[DONE]`,
			}
			for _, f := range frames {
				_, _ = fmt.Fprintf(w, "data: %s\n\n", f)
				if flusher != nil {
					flusher.Flush()
				}
			}
		}
	}))
}

func makeChatRequest(model, protocol string) ChatRequest {
	return ChatRequest{
		SessionID: "sess-1",
		TurnID:    "turn-1",
		Round:     1,
		Model:     model,
		Protocol:  protocol,
		Messages:  []json.RawMessage{json.RawMessage(`{"role":"user","content":"hi"}`)},
	}
}

func TestSSEReader_FramingAndBounds(t *testing.T) {
	input := ": comment line\r\n" +
		"event: custom\r\n" +
		"id: 42\r\n" +
		"data: line1\r\n" +
		"data: line2\r\n" +
		"\r\n" +
		"data: [DONE]\n\n"

	r := NewSSEReader(strings.NewReader(input))

	ev1, err := r.Next()
	if err != nil {
		t.Fatalf("ev1 error: %v", err)
	}
	if ev1.Event != "custom" || ev1.ID != "42" || ev1.Data != "line1\nline2" {
		t.Fatalf("unexpected ev1: %+v", ev1)
	}

	ev2, err := r.Next()
	if err != nil {
		t.Fatalf("ev2 error: %v", err)
	}
	if !ev2.IsDone() {
		t.Fatalf("expected [DONE], got %+v", ev2)
	}

	if _, err := r.Next(); !errors.Is(err, io.EOF) {
		t.Fatalf("expected io.EOF, got %v", err)
	}

	// Enforce MaxLineBytes.
	longLine := "data: " + strings.Repeat("x", 200) + "\n\n"
	boundedLine := NewSSEReaderWithLimits(strings.NewReader(longLine), 64, 1024)
	if _, err := boundedLine.Next(); !errors.Is(err, ErrSSELineTooLong) {
		t.Fatalf("expected ErrSSELineTooLong, got %v", err)
	}

	// Enforce MaxEventBytes across multiple data lines.
	multiLine := "data: " + strings.Repeat("a", 40) + "\ndata: " + strings.Repeat("b", 40) + "\n\n"
	boundedEvent := NewSSEReaderWithLimits(strings.NewReader(multiLine), 128, 60)
	if _, err := boundedEvent.Next(); !errors.Is(err, ErrSSEEventTooLarge) {
		t.Fatalf("expected ErrSSEEventTooLarge, got %v", err)
	}
}

func TestChatProxy_MockOK(t *testing.T) {
	upstream := newMockUpstreamServer(t)
	defer upstream.Close()

	sinks := &recordingSinks{}
	p := NewChatProxy(ChatProxyConfig{
		Resolver: StaticUpstreamResolver{Targets: map[string]UpstreamTarget{
			ProtocolOpenAICompletions: {URL: upstream.URL, APIKey: "sk-test-secret"},
		}},
		AllowPrivate:      true,
		FirstEventTimeout: 2 * time.Second,
		IdleTimeout:       2 * time.Second,
		HeartbeatInterval: 500 * time.Millisecond,
		UsageSink:         sinks,
		AuditSink:         sinks,
	})

	rec := httptest.NewRecorder()
	perr := p.Stream(context.Background(), rec, StreamParams{
		RequestID: "req_ok_1",
		UserID:    "user-1",
		Request:   makeChatRequest("mock-ok", ProtocolOpenAICompletions),
	})
	if perr != nil {
		t.Fatalf("expected nil ProxyError, got %v", perr)
	}
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", rec.Code)
	}
	if ct := rec.Header().Get("Content-Type"); !strings.Contains(ct, "text/event-stream") {
		t.Fatalf("expected text/event-stream, got %q", ct)
	}

	events, _ := parseAllSSE(rec.Body.String())
	if len(events) < 4 {
		t.Fatalf("expected >=4 SSE events, got %d (%+v)", len(events), events)
	}
	if events[0].Event != "meta" {
		t.Fatalf("first event must be meta, got %q", events[0].Event)
	}
	if events[len(events)-1].Event != "done" {
		t.Fatalf("last event must be done, got %q", events[len(events)-1].Event)
	}

	var (
		textBuf   strings.Builder
		doneCount int
		gotUsage  bool
	)
	for _, ev := range events {
		switch ev.Event {
		case "delta":
			var d sseDeltaPayload
			if err := json.Unmarshal([]byte(ev.Data), &d); err != nil {
				t.Fatalf("decode delta: %v", err)
			}
			textBuf.WriteString(d.Text)
		case "usage":
			gotUsage = true
			var u sseUsagePayload
			if err := json.Unmarshal([]byte(ev.Data), &u); err != nil {
				t.Fatalf("decode usage: %v", err)
			}
			if u.TokensIn != 11 || u.TokensOut != 7 || u.Estimated {
				t.Fatalf("unexpected usage payload: %+v", u)
			}
		case "done":
			doneCount++
		case "error":
			t.Fatalf("unexpected error event in mock-ok: %s", ev.Data)
		}
	}
	if textBuf.String() != "你好，同学" {
		t.Fatalf("expected concatenated text '你好，同学', got %q", textBuf.String())
	}
	if doneCount != 1 || !gotUsage {
		t.Fatalf("expected doneCount=1 and gotUsage=true, got %d, %v", doneCount, gotUsage)
	}

	usages, _ := sinks.snapshot()
	if len(usages) != 1 || usages[0].TokensIn != 11 || usages[0].TokensOut != 7 || usages[0].Estimated {
		t.Fatalf("unexpected usage sink records: %+v", usages)
	}
}

func TestChatProxy_MockFailureAndSanitizationMatrix(t *testing.T) {
	upstream := newMockUpstreamServer(t)
	defer upstream.Close()

	sinks := &recordingSinks{}
	p := NewChatProxy(ChatProxyConfig{
		Resolver: StaticUpstreamResolver{Targets: map[string]UpstreamTarget{
			ProtocolOpenAICompletions: {URL: upstream.URL, APIKey: "sk-live-super-secret-999"},
		}},
		AllowPrivate:      true,
		FirstEventTimeout: 120 * time.Millisecond,
		IdleTimeout:       120 * time.Millisecond,
		HeartbeatInterval: 40 * time.Millisecond,
		UsageSink:         sinks,
		AuditSink:         sinks,
	})

	// 1. mock-500 -> pre-header 502 UPSTREAM_ERROR, never leaks marker or key.
	rec := httptest.NewRecorder()
	perr := p.Stream(context.Background(), rec, StreamParams{
		RequestID: "req_500",
		UserID:    "u1",
		Request:   makeChatRequest("mock-500", ProtocolOpenAICompletions),
	})
	if perr == nil || perr.Status != http.StatusBadGateway || perr.Code != ErrCodeUpstreamError {
		t.Fatalf("expected 502 UPSTREAM_ERROR for mock-500, got %+v", perr)
	}
	if strings.Contains(perr.Message, secretMarker) || strings.Contains(perr.Message, "sk-live") {
		t.Fatalf("mock-500 leaked secret in message: %q", perr.Message)
	}
	if rec.Body.Len() != 0 {
		t.Fatalf("pre-header error must not write to ResponseWriter, wrote %q", rec.Body.String())
	}

	// 2. mock-html -> pre-header 502 UPSTREAM_ERROR, never leaks HTML or marker.
	rec = httptest.NewRecorder()
	perr = p.Stream(context.Background(), rec, StreamParams{
		RequestID: "req_html",
		UserID:    "u1",
		Request:   makeChatRequest("mock-html", ProtocolOpenAICompletions),
	})
	if perr == nil || perr.Status != http.StatusBadGateway || perr.Code != ErrCodeUpstreamError {
		t.Fatalf("expected 502 UPSTREAM_ERROR for mock-html, got %+v", perr)
	}
	if strings.Contains(strings.ToLower(perr.Message), "<html") || strings.Contains(perr.Message, secretMarker) {
		t.Fatalf("mock-html leaked upstream HTML/marker: %q", perr.Message)
	}

	// 3. mock-hang -> pre-header 504 UPSTREAM_TIMEOUT.
	rec = httptest.NewRecorder()
	perr = p.Stream(context.Background(), rec, StreamParams{
		RequestID: "req_hang",
		UserID:    "u1",
		Request:   makeChatRequest("mock-hang", ProtocolOpenAICompletions),
	})
	if perr == nil || perr.Status != http.StatusGatewayTimeout || perr.Code != ErrCodeUpstreamTimeout {
		t.Fatalf("expected 504 UPSTREAM_TIMEOUT for mock-hang, got %+v", perr)
	}

	// 4. mock-silent -> 200 SSE with meta first, terminal event: error (UPSTREAM_TIMEOUT), no done.
	rec = httptest.NewRecorder()
	perr = p.Stream(context.Background(), rec, StreamParams{
		RequestID: "req_silent",
		UserID:    "u1",
		Request:   makeChatRequest("mock-silent", ProtocolOpenAICompletions),
	})
	if perr != nil {
		t.Fatalf("expected nil ProxyError for mid-stream silent timeout, got %+v", perr)
	}
	events, _ := parseAllSSE(rec.Body.String())
	if len(events) != 2 || events[0].Event != "meta" || events[1].Event != "error" {
		t.Fatalf("expected [meta, error] for mock-silent, got %+v", events)
	}
	var errPayload sseErrorPayload
	_ = json.Unmarshal([]byte(events[1].Data), &errPayload)
	if errPayload.Code != ErrCodeUpstreamTimeout {
		t.Fatalf("expected UPSTREAM_TIMEOUT, got %+v", errPayload)
	}

	// 5. mock-stream-error -> 200 SSE with meta, delta, terminal event: error (NO done, NO marker/IP/org leak).
	rec = httptest.NewRecorder()
	perr = p.Stream(context.Background(), rec, StreamParams{
		RequestID: "req_stream_err",
		UserID:    "u1",
		Request:   makeChatRequest("mock-stream-error", ProtocolOpenAICompletions),
	})
	if perr != nil {
		t.Fatalf("expected nil ProxyError for stream-error, got %+v", perr)
	}
	raw := rec.Body.String()
	for _, forbidden := range []string{secretMarker, "10.9.9.9", "org-abc123", "daily-quota-exceeded"} {
		if strings.Contains(raw, forbidden) {
			t.Fatalf("stream-error leaked forbidden upstream substring %q in %q", forbidden, raw)
		}
	}
	events, _ = parseAllSSE(raw)
	if len(events) < 3 || events[0].Event != "meta" || events[len(events)-1].Event != "error" {
		t.Fatalf("expected meta..delta..error, got %+v", events)
	}
	for _, ev := range events {
		if ev.Event == "done" {
			t.Fatalf("stream-error must NEVER emit done: %+v", events)
		}
	}

	// Verify all 5 failure cases wrote audit_logs(decision='error').
	_, audits := sinks.snapshot()
	errorAudits := 0
	for _, a := range audits {
		if a.Action == "chat.stream" && a.Decision == "error" {
			errorAudits++
		}
	}
	if errorAudits < 5 {
		t.Fatalf("expected >=5 error audit events, got %d (%+v)", errorAudits, audits)
	}
}

// CRITICAL AUDIT REGRESSION TEST:
// HeartbeatInterval (30ms) MUST emit keepalives WITHOUT resetting IdleTimeout (100ms).
func TestChatProxy_HeartbeatDoesNotResetIdleDeadline(t *testing.T) {
	upstream := newMockUpstreamServer(t)
	defer upstream.Close()

	p := NewChatProxy(ChatProxyConfig{
		Resolver: StaticUpstreamResolver{Targets: map[string]UpstreamTarget{
			ProtocolOpenAICompletions: {URL: upstream.URL, APIKey: "sk-test"},
		}},
		AllowPrivate:      true,
		FirstEventTimeout: 100 * time.Millisecond,
		IdleTimeout:       100 * time.Millisecond,
		HeartbeatInterval: 30 * time.Millisecond,
	})

	start := time.Now()
	rec := httptest.NewRecorder()
	perr := p.Stream(context.Background(), rec, StreamParams{
		RequestID: "req_hb_idle",
		UserID:    "u1",
		Request:   makeChatRequest("mock-stall-after-first", ProtocolOpenAICompletions),
	})
	elapsed := time.Since(start)

	if perr != nil {
		t.Fatalf("expected nil ProxyError after headers committed, got %+v", perr)
	}
	if elapsed < 80*time.Millisecond || elapsed > 600*time.Millisecond {
		t.Fatalf("expected idle timeout near ~100ms despite 30ms heartbeats, took %v", elapsed)
	}

	events, keepalives := parseAllSSE(rec.Body.String())
	if keepalives < 2 {
		t.Fatalf("expected >=2 keepalive comments to fire during 100ms idle window, got %d (raw=%q)", keepalives, rec.Body.String())
	}
	if len(events) < 3 || events[0].Event != "meta" || events[1].Event != "delta" || events[len(events)-1].Event != "error" {
		t.Fatalf("expected [meta, delta, error], got %+v", events)
	}
	var errPayload sseErrorPayload
	_ = json.Unmarshal([]byte(events[len(events)-1].Data), &errPayload)
	if errPayload.Code != ErrCodeUpstreamTimeout {
		t.Fatalf("expected UPSTREAM_TIMEOUT, got %+v", errPayload)
	}
}

func TestChatProxy_ThreeProtocolsAndToolCalls(t *testing.T) {
	upstream := newMockUpstreamServer(t)
	defer upstream.Close()

	p := NewChatProxy(ChatProxyConfig{
		Resolver: StaticUpstreamResolver{Targets: map[string]UpstreamTarget{
			ProtocolOpenAICompletions: {URL: upstream.URL, APIKey: "sk-test"},
			ProtocolOpenAIResponses:   {URL: upstream.URL, APIKey: "sk-test"},
			ProtocolAnthropicMessages: {URL: upstream.URL, APIKey: "sk-ant-test"},
		}},
		AllowPrivate:      true,
		FirstEventTimeout: 2 * time.Second,
		IdleTimeout:       2 * time.Second,
		HeartbeatInterval: -1,
	})

	cases := []struct {
		name         string
		protocol     string
		model        string
		wantText     string
		wantToolName string
		wantToolID   string
		wantIn       int
		wantOut      int
		wantFinish   string
	}{
		{
			name:         "openai_completions_tool_call",
			protocol:     ProtocolOpenAICompletions,
			model:        "mock-tool-call",
			wantText:     "",
			wantToolName: "get_courses",
			wantToolID:   "call_1",
			wantIn:       20,
			wantOut:      9,
			wantFinish:   "tool_calls",
		},
		{
			name:         "openai_responses",
			protocol:     ProtocolOpenAIResponses,
			model:        "mock-responses",
			wantText:     "Responses OK",
			wantToolName: "lookup",
			wantToolID:   "call_resp_1",
			wantIn:       15,
			wantOut:      8,
			wantFinish:   "tool_calls",
		},
		{
			name:         "anthropic_messages",
			protocol:     ProtocolAnthropicMessages,
			model:        "mock-anthropic",
			wantText:     "Claude hello",
			wantToolName: "search_kb",
			wantToolID:   "toolu_1",
			wantIn:       33,
			wantOut:      19,
			wantFinish:   "tool_calls",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			rec := httptest.NewRecorder()
			perr := p.Stream(context.Background(), rec, StreamParams{
				RequestID: "req_" + tc.name,
				UserID:    "u1",
				Request:   makeChatRequest(tc.model, tc.protocol),
			})
			if perr != nil {
				t.Fatalf("unexpected ProxyError: %+v", perr)
			}

			events, _ := parseAllSSE(rec.Body.String())
			if len(events) < 3 || events[0].Event != "meta" || events[len(events)-1].Event != "done" {
				t.Fatalf("bad event envelope: %+v", events)
			}

			var (
				gotText   strings.Builder
				gotTool   *sseToolCallPayload
				gotUsage  *sseUsagePayload
				gotFinish string
			)
			for _, ev := range events {
				switch ev.Event {
				case "delta":
					var d sseDeltaPayload
					_ = json.Unmarshal([]byte(ev.Data), &d)
					gotText.WriteString(d.Text)
				case "tool_call":
					var tool sseToolCallPayload
					if err := json.Unmarshal([]byte(ev.Data), &tool); err != nil {
						t.Fatalf("decode tool_call: %v", err)
					}
					gotTool = &tool
				case "usage":
					var u sseUsagePayload
					_ = json.Unmarshal([]byte(ev.Data), &u)
					gotUsage = &u
				case "done":
					var d sseDonePayload
					_ = json.Unmarshal([]byte(ev.Data), &d)
					gotFinish = d.Finish
				}
			}

			if gotText.String() != tc.wantText {
				t.Fatalf("text=%q, want %q", gotText.String(), tc.wantText)
			}
			if gotTool == nil || gotTool.Name != tc.wantToolName || gotTool.ID != tc.wantToolID {
				t.Fatalf("tool=%+v, want name=%q id=%q", gotTool, tc.wantToolName, tc.wantToolID)
			}
			if gotUsage == nil || gotUsage.TokensIn != tc.wantIn || gotUsage.TokensOut != tc.wantOut || gotUsage.Estimated {
				t.Fatalf("usage=%+v, want in=%d out=%d estimated=false", gotUsage, tc.wantIn, tc.wantOut)
			}
			if gotFinish != tc.wantFinish {
				t.Fatalf("finish=%q, want %q", gotFinish, tc.wantFinish)
			}
		})
	}
}

func TestSearchProxy_ProvidersValidationAndSanitization(t *testing.T) {
	const apiKey = "tvly-top-secret-key-xyz"

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasSuffix(r.URL.Path, "/tavily/search"):
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			if body["api_key"] != apiKey {
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{"results":[{"title":"YNAU","url":"https://www.ynau.edu.cn","content":"云南农业大学"}]}`)

		case strings.HasSuffix(r.URL.Path, "/res/v1/web/search"):
			if r.Header.Get("X-Subscription-Token") != apiKey {
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{"web":{"results":[{"title":"Brave Hit","url":"https://example.org","description":"brave snippet"}]}}`)

		case strings.HasSuffix(r.URL.Path, "/serper/search"):
			if r.Header.Get("X-API-KEY") != apiKey {
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{"organic":[{"title":"Serper Hit","link":"https://example.net","snippet":"serper snippet"}]}`)

		case strings.HasSuffix(r.URL.Path, "/mock/search"):
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{"results":[{"title":"Mock Hit","url":"https://mock.test/a","snippet":"mock snippet"}]}`)

		case strings.HasSuffix(r.URL.Path, "/error/search"):
			w.WriteHeader(http.StatusInternalServerError)
			_, _ = fmt.Fprintf(w, `{"error":"%s key=%s"}`, secretMarker, apiKey)

		case strings.HasSuffix(r.URL.Path, "/huge/search"):
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(bytes.Repeat([]byte("a"), (2<<20)+1024))
		}
	}))
	defer srv.Close()

	// Test all 4 providers.
	providerCases := []struct {
		provider string
		baseURL  string
		wantURL  string
	}{
		{SearchProviderTavily, srv.URL + "/tavily", "https://www.ynau.edu.cn"},
		{SearchProviderBrave, srv.URL, "https://example.org"},
		{SearchProviderSerper, srv.URL + "/serper", "https://example.net"},
		{SearchProviderMock, srv.URL + "/mock/search", "https://mock.test/a"},
	}

	for _, tc := range providerCases {
		t.Run(tc.provider, func(t *testing.T) {
			sp := NewSearchProxy(SearchProxyConfig{
				Provider:     tc.provider,
				APIKey:       apiKey,
				BaseURL:      tc.baseURL,
				AllowPrivate: true,
			})
			res, perr := sp.Search(context.Background(), "u1", "req-1", SearchRequest{
				Query:      "云南农业大学",
				MaxResults: 99, // clamped to 20
			})
			if perr != nil {
				t.Fatalf("search failed: %+v", perr)
			}
			if res.Provider != tc.provider || len(res.Results) != 1 || res.Results[0].URL != tc.wantURL {
				t.Fatalf("unexpected search response: %+v", res)
			}
		})
	}

	// Input validation.
	sp := NewSearchProxy(SearchProxyConfig{
		Provider:     SearchProviderMock,
		APIKey:       apiKey,
		BaseURL:      srv.URL + "/error/search",
		AllowPrivate: true,
	})
	if _, perr := sp.Search(context.Background(), "u1", "r", SearchRequest{Query: "   "}); perr == nil || perr.Status != http.StatusBadRequest {
		t.Fatalf("expected 400 for empty query, got %+v", perr)
	}
	if _, perr := sp.Search(context.Background(), "u1", "r", SearchRequest{Query: strings.Repeat("农", 513)}); perr == nil || perr.Status != http.StatusBadRequest {
		t.Fatalf("expected 400 for >512 rune query, got %+v", perr)
	}

	// Error sanitization: upstream 500 must NEVER leak APIKey or secretMarker.
	_, perr := sp.Search(context.Background(), "u1", "r", SearchRequest{Query: "test"})
	if perr == nil || perr.Status != http.StatusBadGateway {
		t.Fatalf("expected 502 for upstream error, got %+v", perr)
	}
	if strings.Contains(perr.Message, apiKey) || strings.Contains(perr.Message, secretMarker) {
		t.Fatalf("search error leaked upstream secret: %q", perr.Message)
	}

	// Oversized response (>2 MiB) rejected cleanly via ReadBodyLimited.
	hugeSP := NewSearchProxy(SearchProxyConfig{
		Provider:     SearchProviderMock,
		BaseURL:      srv.URL + "/huge/search",
		AllowPrivate: true,
	})
	if _, perr := hugeSP.Search(context.Background(), "u1", "r", SearchRequest{Query: "huge"}); perr == nil || perr.Status != http.StatusBadGateway {
		t.Fatalf("expected 502 for oversized search response, got %+v", perr)
	}

	// SSRF protection when AllowPrivate=false blocks loopback target.
	ssrfSP := NewSearchProxy(SearchProxyConfig{
		Provider:     SearchProviderMock,
		BaseURL:      srv.URL + "/mock/search",
		AllowPrivate: false,
	})
	if _, perr := ssrfSP.Search(context.Background(), "u1", "r", SearchRequest{Query: "ssrf"}); perr == nil || perr.Status != http.StatusBadGateway {
		t.Fatalf("expected 502 when SSRF blocks private target, got %+v", perr)
	}
}

func TestChatProxy_HeartbeatDoesNotResetFirstEventTimeout(t *testing.T) {
	upstream := newMockUpstreamServer(t)
	defer upstream.Close()

	p := NewChatProxy(ChatProxyConfig{
		Resolver: StaticUpstreamResolver{Targets: map[string]UpstreamTarget{
			ProtocolOpenAICompletions: {URL: upstream.URL, APIKey: "sk-test"},
		}},
		AllowPrivate:      true,
		FirstEventTimeout: 100 * time.Millisecond,
		IdleTimeout:       100 * time.Millisecond,
		HeartbeatInterval: 30 * time.Millisecond,
	})

	start := time.Now()
	rec := httptest.NewRecorder()
	perr := p.Stream(context.Background(), rec, StreamParams{
		RequestID: "req_hb_first",
		UserID:    "u1",
		Request:   makeChatRequest("mock-silent", ProtocolOpenAICompletions),
	})
	elapsed := time.Since(start)

	if perr != nil {
		t.Fatalf("expected nil ProxyError, got %+v", perr)
	}
	if elapsed < 80*time.Millisecond || elapsed > 600*time.Millisecond {
		t.Fatalf("expected first-event timeout near ~100ms despite heartbeats, took %v", elapsed)
	}
	events, keepalives := parseAllSSE(rec.Body.String())
	if keepalives < 2 {
		t.Fatalf("expected >=2 keepalives before first-event timeout, got %d", keepalives)
	}
	if len(events) != 2 || events[0].Event != "meta" || events[1].Event != "error" {
		t.Fatalf("expected [meta, error], got %+v", events)
	}
}

func TestChatProxy_ClientCancelPropagatesToUpstream(t *testing.T) {
	upstreamCanceled := make(chan struct{}, 1)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, "data: {\"choices\":[{\"delta\":{\"content\":\"chunk\"}}]}\n\n")
		if f, ok := w.(http.Flusher); ok {
			f.Flush()
		}
		<-r.Context().Done()
		upstreamCanceled <- struct{}{}
	}))
	defer upstream.Close()

	p := NewChatProxy(ChatProxyConfig{
		Resolver: StaticUpstreamResolver{Targets: map[string]UpstreamTarget{
			ProtocolOpenAICompletions: {URL: upstream.URL, APIKey: "sk-test"},
		}},
		AllowPrivate:      true,
		FirstEventTimeout: 2 * time.Second,
		IdleTimeout:       2 * time.Second,
		HeartbeatInterval: -1,
	})

	ctx, cancel := context.WithCancel(context.Background())
	go func() {
		time.Sleep(50 * time.Millisecond)
		cancel()
	}()

	rec := httptest.NewRecorder()
	perr := p.Stream(ctx, rec, StreamParams{
		RequestID: "req_cancel",
		UserID:    "u1",
		Request:   makeChatRequest("mock-ok", ProtocolOpenAICompletions),
	})
	if perr != nil {
		t.Fatalf("expected nil ProxyError on mid-stream client cancel, got %+v", perr)
	}

	select {
	case <-upstreamCanceled:
	case <-time.After(time.Second):
		t.Fatal("client cancellation did not propagate to upstream request context")
	}
}
