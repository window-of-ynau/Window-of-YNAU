package proxy

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestGeminiCodec_ResolveEndpoint(t *testing.T) {
	codec, ok := LookupChatCodec(ProtocolGeminiGenerate)
	if !ok {
		t.Fatalf("gemini_generate codec not registered")
	}
	if codec.Kind() != UpstreamGeminiGenerate {
		t.Fatalf("Kind() = %q, want %q", codec.Kind(), UpstreamGeminiGenerate)
	}

	cases := []struct {
		name    string
		baseURL string
		model   string
		want    string
		wantErr bool
	}{
		{
			name:    "bare_host",
			baseURL: "https://generativelanguage.googleapis.com",
			model:   "gemini-2.5-flash",
			want:    "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse",
		},
		{
			name:    "trailing_slash",
			baseURL: "https://generativelanguage.googleapis.com/",
			model:   "gemini-2.5-pro",
			want:    "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse",
		},
		{
			name:    "v1beta_prefix",
			baseURL: "https://generativelanguage.googleapis.com/v1beta/",
			model:   "gemini-2.5-flash",
			want:    "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse",
		},
		{
			name:    "v1_prefix",
			baseURL: "https://proxy.example.com/custom/v1",
			model:   "gemini-2.0-flash",
			want:    "https://proxy.example.com/custom/v1/models/gemini-2.0-flash:streamGenerateContent?alt=sse",
		},
		{
			name:    "full_endpoint_adds_alt_sse",
			baseURL: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?foo=bar",
			model:   "ignored",
			want:    "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse&foo=bar",
		},
		{
			name:    "escapes_model_path_segment",
			baseURL: "https://generativelanguage.googleapis.com",
			model:   "gemini/custom model",
			want:    "https://generativelanguage.googleapis.com/v1beta/models/gemini%2Fcustom%20model:streamGenerateContent?alt=sse",
		},
		{
			name:    "missing_model_errors",
			baseURL: "https://generativelanguage.googleapis.com",
			model:   "   ",
			wantErr: true,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := codec.ResolveEndpoint(tc.baseURL, tc.model)
			if tc.wantErr {
				if err == nil {
					t.Fatalf("expected error, got %q", got)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if got != tc.want {
				t.Fatalf("ResolveEndpoint = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestGeminiCodec_ApplyHeaders(t *testing.T) {
	codec, _ := LookupChatCodec(ProtocolGeminiGenerate)

	req, _ := http.NewRequest(http.MethodPost, "https://example.com", nil)
	codec.ApplyHeaders(req, UpstreamTarget{
		APIKey:       "AIza-test-secret",
		ExtraHeaders: map[string]string{"X-Custom": "yes"},
	})
	if got := req.Header.Get("x-goog-api-key"); got != "AIza-test-secret" {
		t.Fatalf("x-goog-api-key = %q, want AIza-test-secret", got)
	}
	if got := req.Header.Get("Authorization"); got != "" {
		t.Fatalf("unexpected Authorization header: %q", got)
	}
	if got := req.Header.Get("X-Custom"); got != "yes" {
		t.Fatalf("X-Custom = %q, want yes", got)
	}

	// Custom AuthHeader overrides x-goog-api-key.
	req2, _ := http.NewRequest(http.MethodPost, "https://example.com", nil)
	codec.ApplyHeaders(req2, UpstreamTarget{
		APIKey:     "Bearer proxy-token",
		AuthHeader: "Authorization",
	})
	if got := req2.Header.Get("Authorization"); got != "Bearer proxy-token" {
		t.Fatalf("Authorization = %q, want Bearer proxy-token", got)
	}
	if got := req2.Header.Get("x-goog-api-key"); got != "" {
		t.Fatalf("expected empty x-goog-api-key when AuthHeader is set, got %q", got)
	}
}

func TestGeminiCodec_BuildBody(t *testing.T) {
	codec, _ := LookupChatCodec(ProtocolGeminiGenerate)
	temp := 0.3

	req := ChatRequest{
		SessionID:       "s1",
		TurnID:          "t1",
		Model:           "gemini-2.5-flash",
		Protocol:        ProtocolGeminiGenerate,
		System:          json.RawMessage(`"Top-level system"`),
		Temperature:     &temp,
		MaxOutputTokens: 1024,
		Messages: []json.RawMessage{
			json.RawMessage(`{"role":"system","content":"Message system"}`),
			json.RawMessage(`{"role":"user","content":"查一下第3周课表"}`),
			json.RawMessage(`{"role":"assistant","content":"好的，我来查询","tool_calls":[{"id":"call_1","type":"function","function":{"name":"get_courses","arguments":"{\"week\":3}"}}]}`),
			json.RawMessage(`{"role":"tool","tool_call_id":"call_1","content":"{\"courses\":[\"高等数学\"]}"}`),
			json.RawMessage(`{"role":"user","content":"谢谢"}`),
		},
		Tools: []json.RawMessage{
			json.RawMessage(`{"type":"function","function":{"name":"get_courses","description":"Query timetable","parameters":{"type":"object","properties":{"week":{"type":"integer"}}}}}`),
		},
	}

	raw, err := codec.BuildBody(req, "gemini-2.5-flash")
	if err != nil {
		t.Fatalf("BuildBody error: %v", err)
	}

	var parsed struct {
		SystemInstruction *struct {
			Parts []struct {
				Text string `json:"text"`
			} `json:"parts"`
		} `json:"systemInstruction"`
		Contents []struct {
			Role  string `json:"role"`
			Parts []struct {
				Text         string `json:"text,omitempty"`
				FunctionCall *struct {
					Name string         `json:"name"`
					Args map[string]any `json:"args"`
				} `json:"functionCall,omitempty"`
				FunctionResponse *struct {
					Name     string         `json:"name"`
					Response map[string]any `json:"response"`
				} `json:"functionResponse,omitempty"`
			} `json:"parts"`
		} `json:"contents"`
		Tools []struct {
			FunctionDeclarations []struct {
				Name        string         `json:"name"`
				Description string         `json:"description"`
				Parameters  map[string]any `json:"parameters"`
			} `json:"functionDeclarations"`
		} `json:"tools"`
		GenerationConfig *struct {
			Temperature     float64 `json:"temperature"`
			MaxOutputTokens int     `json:"maxOutputTokens"`
		} `json:"generationConfig"`
	}
	if err := json.Unmarshal(raw, &parsed); err != nil {
		t.Fatalf("unmarshal built body: %v (raw=%s)", err, raw)
	}

	if parsed.SystemInstruction == nil || len(parsed.SystemInstruction.Parts) != 1 {
		t.Fatalf("missing systemInstruction: %s", raw)
	}
	if got := parsed.SystemInstruction.Parts[0].Text; got != "Top-level system\n\nMessage system" {
		t.Fatalf("systemInstruction text = %q", got)
	}

	if len(parsed.Contents) != 4 {
		t.Fatalf("expected 4 contents entries, got %d (%s)", len(parsed.Contents), raw)
	}
	if parsed.Contents[0].Role != "user" || parsed.Contents[0].Parts[0].Text != "查一下第3周课表" {
		t.Fatalf("unexpected contents[0]: %+v", parsed.Contents[0])
	}
	if parsed.Contents[1].Role != "model" || len(parsed.Contents[1].Parts) != 2 ||
		parsed.Contents[1].Parts[1].FunctionCall == nil ||
		parsed.Contents[1].Parts[1].FunctionCall.Name != "get_courses" {
		t.Fatalf("unexpected contents[1]: %+v", parsed.Contents[1])
	}
	if parsed.Contents[2].Role != "user" || len(parsed.Contents[2].Parts) != 1 ||
		parsed.Contents[2].Parts[0].FunctionResponse == nil ||
		parsed.Contents[2].Parts[0].FunctionResponse.Name != "get_courses" {
		t.Fatalf("unexpected contents[2] (tool response): %+v", parsed.Contents[2])
	}
	if parsed.Contents[3].Role != "user" || parsed.Contents[3].Parts[0].Text != "谢谢" {
		t.Fatalf("unexpected contents[3]: %+v", parsed.Contents[3])
	}

	if len(parsed.Tools) != 1 || len(parsed.Tools[0].FunctionDeclarations) != 1 ||
		parsed.Tools[0].FunctionDeclarations[0].Name != "get_courses" {
		t.Fatalf("unexpected tools: %+v", parsed.Tools)
	}
	if parsed.GenerationConfig == nil || parsed.GenerationConfig.Temperature != 0.3 || parsed.GenerationConfig.MaxOutputTokens != 1024 {
		t.Fatalf("unexpected generationConfig: %+v", parsed.GenerationConfig)
	}
}

func TestChatProxy_GeminiStreamingAndErrors(t *testing.T) {
	const apiKey = "AIza-super-secret-gemini-key"

	var lastPath, lastQuery, lastKey string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		lastPath = r.URL.Path
		lastQuery = r.URL.RawQuery
		lastKey = r.Header.Get("x-goog-api-key")

		flusher, _ := w.(http.Flusher)
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)

		switch {
		case strings.Contains(r.URL.Path, "gemini-tool"):
			frames := []string{
				`{"candidates":[{"content":{"role":"model","parts":[{"text":"查询中 "}]}}]}`,
				`{"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"get_courses","args":{"week":3}}}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":42,"candidatesTokenCount":17}}`,
			}
			for _, f := range frames {
				_, _ = fmt.Fprintf(w, "data: %s\n\n", f)
				if flusher != nil {
					flusher.Flush()
				}
			}

		case strings.Contains(r.URL.Path, "gemini-length"):
			frames := []string{
				`{"candidates":[{"content":{"role":"model","parts":[{"text":"截断回答"}]},"finishReason":"MAX_TOKENS"}],"usageMetadata":{"promptTokenCount":10,"candidatesTokenCount":50}}`,
			}
			for _, f := range frames {
				_, _ = fmt.Fprintf(w, "data: %s\n\n", f)
				if flusher != nil {
					flusher.Flush()
				}
			}

		case strings.Contains(r.URL.Path, "gemini-stream-err"):
			frames := []string{
				`{"candidates":[{"content":{"role":"model","parts":[{"text":"部分输出"}]}}]}`,
				fmt.Sprintf(`{"error":{"code":429,"message":"%s quota exceeded for key %s","status":"RESOURCE_EXHAUSTED"}}`, secretMarker, apiKey),
			}
			for _, f := range frames {
				_, _ = fmt.Fprintf(w, "data: %s\n\n", f)
				if flusher != nil {
					flusher.Flush()
				}
			}
		}
	}))
	defer srv.Close()

	rec := &outcomeRecorder{}
	p := NewChatProxy(ChatProxyConfig{
		Pool: StaticUpstreamPool{
			Targets: map[UpstreamKind]UpstreamTarget{
				UpstreamGeminiGenerate: {URL: srv.URL, APIKey: apiKey},
			},
			OnReport: rec.onReport,
		},
		AllowPrivate:      true,
		FirstEventTimeout: 2 * time.Second,
		IdleTimeout:       2 * time.Second,
		HeartbeatInterval: -1,
	})

	// 1. Streaming text + functionCall + usageMetadata + STOP->tool_calls.
	w := httptest.NewRecorder()
	if perr := p.Stream(context.Background(), w, StreamParams{
		RequestID: "req-gem-tool",
		UserID:    "u1",
		Request:   makeChatRequest("gemini-tool", ProtocolGeminiGenerate),
	}); perr != nil {
		t.Fatalf("unexpected ProxyError: %+v", perr)
	}
	if lastPath != "/v1beta/models/gemini-tool:streamGenerateContent" || lastQuery != "alt=sse" || lastKey != apiKey {
		t.Fatalf("upstream request mismatch: path=%q query=%q key=%q", lastPath, lastQuery, lastKey)
	}

	events, _ := parseAllSSE(w.Body.String())
	if len(events) < 4 || events[0].Event != "meta" || events[len(events)-1].Event != "done" {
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
			var tc sseToolCallPayload
			_ = json.Unmarshal([]byte(ev.Data), &tc)
			gotTool = &tc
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
	if gotText.String() != "查询中 " {
		t.Fatalf("text = %q, want %q", gotText.String(), "查询中 ")
	}
	if gotTool == nil || gotTool.Name != "get_courses" || string(gotTool.Arguments) != `{"week":3}` {
		t.Fatalf("unexpected tool_call: %+v", gotTool)
	}
	if gotUsage == nil || gotUsage.TokensIn != 42 || gotUsage.TokensOut != 17 || gotUsage.Estimated {
		t.Fatalf("unexpected usage: %+v", gotUsage)
	}
	if gotFinish != "tool_calls" {
		t.Fatalf("finish = %q, want tool_calls", gotFinish)
	}

	// 2. MAX_TOKENS -> length.
	w2 := httptest.NewRecorder()
	if perr := p.Stream(context.Background(), w2, StreamParams{
		RequestID: "req-gem-len",
		UserID:    "u1",
		Request:   makeChatRequest("gemini-length", ProtocolGeminiGenerate),
	}); perr != nil {
		t.Fatalf("unexpected ProxyError: %+v", perr)
	}
	events2, _ := parseAllSSE(w2.Body.String())
	var d2 sseDonePayload
	_ = json.Unmarshal([]byte(events2[len(events2)-1].Data), &d2)
	if d2.Finish != "length" {
		t.Fatalf("finish = %q, want length", d2.Finish)
	}

	// 3. Mid-stream error chunk is sanitized and never emits done.
	w3 := httptest.NewRecorder()
	if perr := p.Stream(context.Background(), w3, StreamParams{
		RequestID: "req-gem-err",
		UserID:    "u1",
		Request:   makeChatRequest("gemini-stream-err", ProtocolGeminiGenerate),
	}); perr != nil {
		t.Fatalf("unexpected ProxyError: %+v", perr)
	}
	raw3 := w3.Body.String()
	for _, forbidden := range []string{secretMarker, apiKey, "RESOURCE_EXHAUSTED"} {
		if strings.Contains(raw3, forbidden) {
			t.Fatalf("gemini stream error leaked %q in %q", forbidden, raw3)
		}
	}
	events3, _ := parseAllSSE(raw3)
	if len(events3) < 3 || events3[len(events3)-1].Event != "error" {
		t.Fatalf("expected terminal error event, got %+v", events3)
	}
	for _, ev := range events3 {
		if ev.Event == "done" {
			t.Fatalf("gemini error stream must never emit done")
		}
	}

	outcomes := rec.snapshot()
	if len(outcomes) != 3 || !outcomes[0].outcome.Success || !outcomes[1].outcome.Success || outcomes[2].outcome.Success {
		t.Fatalf("unexpected recorded outcomes: %+v", outcomes)
	}
}
