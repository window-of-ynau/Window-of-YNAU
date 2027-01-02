package proxy

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"sort"
	"strings"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/window-of-ynau/yunong/server/internal/ssrf"
)

const (
	ProtocolOpenAICompletions = "openai_completions"
	ProtocolOpenAIResponses   = "openai_responses"
	ProtocolAnthropicMessages = "anthropic_messages"

	ErrCodeValidation      = "VALIDATION_ERROR"
	ErrCodeUpstreamError   = "UPSTREAM_ERROR"
	ErrCodeUpstreamTimeout = "UPSTREAM_TIMEOUT"

	// Sanitized public messages — NEVER contain upstream raw bodies, URLs, IPs, or keys.
	PublicMsgUpstreamError   = "模型服务暂时不可用，请稍后重试"
	PublicMsgUpstreamTimeout = "模型服务响应超时，请稍后重试"

	defaultFirstEventTimeout = 30 * time.Second
	defaultIdleTimeout       = 30 * time.Second
	defaultHeartbeatInterval = 15 * time.Second
	maxIdentifierLen         = 128
	defaultAnthropicVersion  = "2023-06-01"
	defaultAnthropicMaxTok   = 4096
)

// ProxyError represents a pre-header HTTP error suitable for the unified JSON error envelope.
// Its Message is ALWAYS sanitized and safe to return directly to end users.
type ProxyError struct {
	Status  int
	Code    string
	Message string
}

func (e *ProxyError) Error() string {
	return fmt.Sprintf("%s (%d): %s", e.Code, e.Status, e.Message)
}

// ChatRequest matches the Yunong `/api/v1/chat/stream` wire contract.
type ChatRequest struct {
	SessionID            string            `json:"session_id"`
	TurnID               string            `json:"turn_id"`
	Round                int               `json:"round"`
	Model                string            `json:"model"`
	Protocol             string            `json:"protocol"`
	Messages             []json.RawMessage `json:"messages"`
	Tools                []json.RawMessage `json:"tools,omitempty"`
	ToolChoice           json.RawMessage   `json:"tool_choice,omitempty"`
	MaxOutputTokens      int               `json:"max_output_tokens,omitempty"`
	Temperature          *float64          `json:"temperature,omitempty"`
	Stream               *bool             `json:"stream,omitempty"`
	EstimatedInputTokens int               `json:"estimated_input_tokens,omitempty"`
	System               json.RawMessage   `json:"system,omitempty"`
}

// Validate enforces basic request invariants before contacting any upstream.
func (r *ChatRequest) Validate() *ProxyError {
	if strings.TrimSpace(r.SessionID) == "" || len(r.SessionID) > maxIdentifierLen {
		return &ProxyError{Status: http.StatusUnprocessableEntity, Code: ErrCodeValidation, Message: "session_id 缺失或超过长度上限"}
	}
	if strings.TrimSpace(r.TurnID) == "" || len(r.TurnID) > maxIdentifierLen {
		return &ProxyError{Status: http.StatusUnprocessableEntity, Code: ErrCodeValidation, Message: "turn_id 缺失或超过长度上限"}
	}
	if strings.TrimSpace(r.Model) == "" || len(r.Model) > maxIdentifierLen {
		return &ProxyError{Status: http.StatusUnprocessableEntity, Code: ErrCodeValidation, Message: "model 缺失或超过长度上限"}
	}
	if r.Round < 0 {
		return &ProxyError{Status: http.StatusUnprocessableEntity, Code: ErrCodeValidation, Message: "round 不能为负数"}
	}
	if r.MaxOutputTokens < 0 || r.MaxOutputTokens > 32768 {
		return &ProxyError{Status: http.StatusUnprocessableEntity, Code: ErrCodeValidation, Message: "max_output_tokens 超出允许范围（0-32768）"}
	}
	if r.Temperature != nil && (*r.Temperature < 0 || *r.Temperature > 2.0) {
		return &ProxyError{Status: http.StatusUnprocessableEntity, Code: ErrCodeValidation, Message: "temperature 超出允许范围（0-2）"}
	}
	if r.Round == 0 {
		r.Round = 1
	}
	switch r.Protocol {
	case ProtocolOpenAICompletions, ProtocolOpenAIResponses, ProtocolAnthropicMessages:
	default:
		return &ProxyError{Status: http.StatusUnprocessableEntity, Code: ErrCodeValidation, Message: "不支持的协议类型"}
	}
	if len(r.Messages) == 0 {
		return &ProxyError{Status: http.StatusUnprocessableEntity, Code: ErrCodeValidation, Message: "messages 不能为空"}
	}
	return nil
}

// UpstreamTarget holds the resolved upstream endpoint and server-side credential.
type UpstreamTarget struct {
	URL           string
	APIKey        string
	AuthHeader    string
	ExtraHeaders  map[string]string
	UpstreamModel string
}

// UpstreamResolver resolves the upstream target for a given protocol and model.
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

// UsageReport carries final token counts for a completed chat stream.
type UsageReport struct {
	UserID    string
	SessionID string
	TurnID    string
	Round     int
	Model     string
	Protocol  string
	TokensIn  int
	TokensOut int
	Estimated bool
}

// UsageSink records completed stream token usage (e.g. sampled usage_samples table).
type UsageSink interface {
	RecordUsage(ctx context.Context, report UsageReport)
}

// UsageSinkFunc adapts a plain function to UsageSink.
type UsageSinkFunc func(ctx context.Context, report UsageReport)

// RecordUsage invokes f.
func (f UsageSinkFunc) RecordUsage(ctx context.Context, report UsageReport) {
	if f != nil {
		f(ctx, report)
	}
}

// AuditEvent carries a sanitized audit trail record for proxy calls.
type AuditEvent struct {
	UserID    string
	RequestID string
	Action    string
	Decision  string
	Reason    string
}

// AuditSink records sanitized proxy audit events (e.g. audit_logs).
type AuditSink interface {
	RecordAudit(ctx context.Context, event AuditEvent)
}

// AuditSinkFunc adapts a plain function to AuditSink.
type AuditSinkFunc func(ctx context.Context, event AuditEvent)

// RecordAudit invokes f.
func (f AuditSinkFunc) RecordAudit(ctx context.Context, event AuditEvent) {
	if f != nil {
		f(ctx, event)
	}
}

// ChatProxyConfig controls timeouts, SSRF policy, and callbacks for ChatProxy.
type ChatProxyConfig struct {
	Resolver          UpstreamResolver
	HTTPClient        *http.Client // optional; defaults to ssrf.NewSafeHTTPClient
	AllowPrivate      bool         // ONLY for local E2E mock upstreams; false in production
	FirstEventTimeout time.Duration
	IdleTimeout       time.Duration
	HeartbeatInterval time.Duration
	UsageSink         UsageSink
	AuditSink         AuditSink
}

// StreamParams supplies per-request identity and payload to ChatProxy.Stream.
type StreamParams struct {
	RequestID string
	UserID    string
	Request   ChatRequest
	// OnBeforeTerminal is invoked right before emitting a terminal SSE frame
	// (`event: done` or `event: error`) and after usage/audit sinks complete.
	// Callers use it to release per-user TurnGate permits before the client
	// can observe the terminal frame and immediately send the next turn/round.
	OnBeforeTerminal func()
}

// ChatProxy proxies LLM streaming requests across all three supported protocols
// and emits Yunong's unified SSE contract.
type ChatProxy struct {
	cfg    ChatProxyConfig
	client *http.Client
}

// NewChatProxy constructs a ChatProxy with safe defaults.
func NewChatProxy(cfg ChatProxyConfig) *ChatProxy {
	if cfg.FirstEventTimeout <= 0 {
		cfg.FirstEventTimeout = defaultFirstEventTimeout
	}
	if cfg.IdleTimeout <= 0 {
		cfg.IdleTimeout = defaultIdleTimeout
	}
	if cfg.HeartbeatInterval < 0 {
		cfg.HeartbeatInterval = 0
	} else if cfg.HeartbeatInterval == 0 {
		cfg.HeartbeatInterval = defaultHeartbeatInterval
	}

	client := cfg.HTTPClient
	if client == nil {
		client = ssrf.NewSafeHTTPClient(ssrf.Options{
			AllowPrivate: cfg.AllowPrivate,
			DialTimeout:  minDuration(cfg.FirstEventTimeout, 10*time.Second),
			// ClientTimeout MUST remain 0 for long-lived SSE streams; open/first-event
			// and persistent idle deadlines are enforced explicitly below.
		})
	}

	return &ChatProxy{
		cfg:    cfg,
		client: client,
	}
}

// SSE wire payload structs matching scripts/e2e-chat.py and Flutter ModelClient.
type sseMetaPayload struct {
	ReqID     string `json:"req_id"`
	RequestID string `json:"request_id"`
	TurnID    string `json:"turn_id"`
	Round     int    `json:"round"`
	Model     string `json:"model"`
	Protocol  string `json:"protocol"`
}

type sseDeltaPayload struct {
	Text string `json:"text"`
}

type sseToolCallPayload struct {
	ID        string          `json:"id"`
	Name      string          `json:"name"`
	Arguments json.RawMessage `json:"arguments"`
	Index     *int            `json:"index,omitempty"`
}

type sseUsagePayload struct {
	TokensIn  int  `json:"tokens_in"`
	TokensOut int  `json:"tokens_out"`
	Estimated bool `json:"estimated"`
}

type sseDonePayload struct {
	Finish string `json:"finish"`
}

type sseErrorPayload struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

// Stream executes the upstream LLM call and writes the unified SSE response to w.
//
// Return contract:
//   - If an error occurs BEFORE SSE headers are written (validation, connect/header
//     timeout -> 504, non-2xx upstream -> 502, non-SSE 200 -> 502), Stream returns a
//     sanitized *ProxyError without touching w so the caller can write its JSON envelope.
//   - Once HTTP 200 SSE headers and `event: meta` are written, Stream owns the response
//     lifecycle, emits terminal `event: error` or `event: done`, and returns nil.
func (p *ChatProxy) Stream(ctx context.Context, w http.ResponseWriter, params StreamParams) *ProxyError {
	req := params.Request
	if verr := req.Validate(); verr != nil {
		return verr
	}
	if p.cfg.Resolver == nil {
		p.recordAudit(ctx, params, "error", "upstream_unconfigured")
		return &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}
	}

	target, err := p.cfg.Resolver.ResolveChat(ctx, req.Protocol, req.Model)
	if err != nil {
		p.recordAudit(ctx, params, "error", "upstream_resolve_failed")
		return &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}
	}

	endpointURL, err := resolveChatEndpointURL(target.URL, req.Protocol, p.cfg.AllowPrivate)
	if err != nil {
		p.recordAudit(ctx, params, "error", "upstream_invalid_url")
		return &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}
	}

	bodyBytes, err := buildUpstreamChatBody(req, target.UpstreamModel)
	if err != nil {
		p.recordAudit(ctx, params, "error", "upstream_encode_failed")
		return &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}
	}

	upCtx, cancelUp := context.WithCancel(ctx)
	defer cancelUp()

	upReq, err := http.NewRequestWithContext(upCtx, http.MethodPost, endpointURL, bytes.NewReader(bodyBytes))
	if err != nil {
		p.recordAudit(ctx, params, "error", "upstream_request_build_failed")
		return &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}
	}
	applyUpstreamHeaders(upReq, req.Protocol, target)

	// Bound ONLY the open/response-header phase with FirstEventTimeout.
	// Once headers arrive, openTimer is stopped and upCtx remains active for the stream.
	var openTimedOut atomic.Bool
	openTimer := time.AfterFunc(p.cfg.FirstEventTimeout, func() {
		openTimedOut.Store(true)
		cancelUp()
	})
	resp, err := p.client.Do(upReq)
	openTimer.Stop()

	if openTimedOut.Load() {
		if resp != nil && resp.Body != nil {
			_ = resp.Body.Close()
		}
		p.recordAudit(ctx, params, "error", "upstream_open_timeout")
		return &ProxyError{Status: http.StatusGatewayTimeout, Code: ErrCodeUpstreamTimeout, Message: PublicMsgUpstreamTimeout}
	}
	if err != nil {
		if ctx.Err() != nil {
			// Client disconnected before upstream responded.
			p.recordAudit(ctx, params, "error", "client_canceled")
			return &ProxyError{Status: 499, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}
		}
		if isTimeoutErr(err) {
			p.recordAudit(ctx, params, "error", "upstream_open_timeout")
			return &ProxyError{Status: http.StatusGatewayTimeout, Code: ErrCodeUpstreamTimeout, Message: PublicMsgUpstreamTimeout}
		}
		p.recordAudit(ctx, params, "error", "upstream_connect_error")
		return &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}
	}

	// Validate upstream HTTP status BEFORE committing SSE response headers.
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		_ = resp.Body.Close()
		p.recordAudit(ctx, params, "error", fmt.Sprintf("upstream_http_%d", resp.StatusCode))
		return &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}
	}

	// Validate upstream Content-Type is text/event-stream (blocks SSO/captive-portal HTML hijacks).
	contentType := strings.ToLower(resp.Header.Get("Content-Type"))
	if !strings.Contains(contentType, "text/event-stream") {
		_ = resp.Body.Close()
		p.recordAudit(ctx, params, "error", "upstream_non_sse")
		return &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}
	}

	// Commit SSE headers and emit `event: meta` as the guaranteed FIRST event.
	WriteSSEHeaders(w)
	sseWriter := NewSSEWriter(w)
	if err := sseWriter.WriteEvent("meta", sseMetaPayload{
		ReqID:     params.RequestID,
		RequestID: params.RequestID,
		TurnID:    req.TurnID,
		Round:     req.Round,
		Model:     req.Model,
		Protocol:  req.Protocol,
	}); err != nil {
		_ = resp.Body.Close()
		return nil
	}

	// Start dedicated upstream SSE reader goroutine.
	// Canceling upCtx unblocks resp.Body.Read cleanly without racing with resp.Body.Close.
	type readResult struct {
		ev  SSEEvent
		err error
	}
	eventsCh := make(chan readResult, 8)
	readerDone := make(chan struct{})
	go func() {
		defer close(readerDone)
		defer close(eventsCh)
		reader := NewSSEReader(resp.Body)
		for {
			ev, readErr := reader.Next()
			select {
			case eventsCh <- readResult{ev: ev, err: readErr}:
			case <-upCtx.Done():
				return
			}
			if readErr != nil {
				return
			}
		}
	}()

	defer func() {
		cancelUp()
		<-readerDone
		_ = resp.Body.Close()
	}()

	// CRITICAL AUDIT FIX:
	// Track a persistent upstream deadline timer that starts at FirstEventTimeout
	// and is ONLY reset (to IdleTimeout) when a real upstream event arrives.
	// The independent heartbeatTicker writes `: keepalive\n\n` and NEVER resets deadlineTimer.
	deadlineTimer := time.NewTimer(p.cfg.FirstEventTimeout)
	defer deadlineTimer.Stop()

	var heartbeatC <-chan time.Time
	if p.cfg.HeartbeatInterval > 0 {
		ticker := time.NewTicker(p.cfg.HeartbeatInterval)
		defer ticker.Stop()
		heartbeatC = ticker.C
	}

	translator := newProtocolTranslator(req.Protocol)
	firstEventSeen := false
	var outputTextLen int

	releaseBeforeTerminal := func() {
		if params.OnBeforeTerminal != nil {
			params.OnBeforeTerminal()
		}
	}

	emitCompletion := func() {
		for _, tc := range translator.flushPendingToolCalls() {
			if err := sseWriter.WriteEvent("tool_call", tc); err != nil {
				return
			}
		}
		tokensIn, tokensOut, estimated := translator.finalizeUsage(req.EstimatedInputTokens, outputTextLen)
		if err := sseWriter.WriteEvent("usage", sseUsagePayload{
			TokensIn:  tokensIn,
			TokensOut: tokensOut,
			Estimated: estimated,
		}); err != nil {
			return
		}
		if p.cfg.UsageSink != nil {
			p.cfg.UsageSink.RecordUsage(context.WithoutCancel(ctx), UsageReport{
				UserID:    params.UserID,
				SessionID: req.SessionID,
				TurnID:    req.TurnID,
				Round:     req.Round,
				Model:     req.Model,
				Protocol:  req.Protocol,
				TokensIn:  tokensIn,
				TokensOut: tokensOut,
				Estimated: estimated,
			})
		}
		releaseBeforeTerminal()
		finishReason := translator.finishReason()
		_ = sseWriter.WriteEvent("done", sseDonePayload{Finish: finishReason})
	}

	for {
		select {
		case <-ctx.Done():
			return nil

		case <-heartbeatC:
			// Keepalive comment ONLY; MUST NOT reset deadlineTimer!
			if err := sseWriter.WriteKeepalive(); err != nil {
				return nil
			}

		case <-deadlineTimer.C:
			reason := "upstream_idle_timeout"
			if !firstEventSeen {
				reason = "upstream_first_event_timeout"
			}
			p.recordAudit(ctx, params, "error", reason)
			releaseBeforeTerminal()
			_ = sseWriter.WriteEvent("error", sseErrorPayload{
				Code:    ErrCodeUpstreamTimeout,
				Message: PublicMsgUpstreamTimeout,
			})
			return nil

		case res, ok := <-eventsCh:
			if !ok {
				emitCompletion()
				return nil
			}
			if res.err != nil {
				if errors.Is(res.err, io.EOF) {
					emitCompletion()
					return nil
				}
				p.recordAudit(ctx, params, "error", "upstream_stream_read_error")
				releaseBeforeTerminal()
				_ = sseWriter.WriteEvent("error", sseErrorPayload{
					Code:    ErrCodeUpstreamError,
					Message: PublicMsgUpstreamError,
				})
				return nil
			}

			// A real upstream SSE event arrived: mark first event and reset persistent idle deadline.
			firstEventSeen = true
			resetTimer(deadlineTimer, p.cfg.IdleTimeout)

			if res.ev.IsDone() {
				emitCompletion()
				return nil
			}

			out, done, streamErr := translator.translate(res.ev)
			if streamErr {
				// Terminal sanitized error; NEVER emit `done`, NEVER leak upstream text.
				p.recordAudit(ctx, params, "error", "upstream_stream_error")
				releaseBeforeTerminal()
				_ = sseWriter.WriteEvent("error", sseErrorPayload{
					Code:    ErrCodeUpstreamError,
					Message: PublicMsgUpstreamError,
				})
				return nil
			}

			for _, delta := range out.deltas {
				if delta == "" {
					continue
				}
				outputTextLen += utf8.RuneCountInString(delta)
				if err := sseWriter.WriteEvent("delta", sseDeltaPayload{Text: delta}); err != nil {
					return nil
				}
			}
			for _, tc := range out.toolCalls {
				if err := sseWriter.WriteEvent("tool_call", tc); err != nil {
					return nil
				}
			}
			if done {
				emitCompletion()
				return nil
			}
		}
	}
}

func (p *ChatProxy) recordAudit(ctx context.Context, params StreamParams, decision, reason string) {
	if p.cfg.AuditSink == nil {
		return
	}
	p.cfg.AuditSink.RecordAudit(context.WithoutCancel(ctx), AuditEvent{
		UserID:    params.UserID,
		RequestID: params.RequestID,
		Action:    "chat.stream",
		Decision:  decision,
		Reason:    reason,
	})
}

func resolveChatEndpointURL(rawURL, protocol string, allowPrivate bool) (string, error) {
	u, err := ssrf.ValidateURL(rawURL, allowPrivate)
	if err != nil {
		return "", err
	}
	trimmedPath := strings.TrimRight(u.Path, "/")
	switch protocol {
	case ProtocolOpenAICompletions:
		if strings.HasSuffix(trimmedPath, "/chat/completions") {
			// already full endpoint
		} else if strings.HasSuffix(trimmedPath, "/v1") {
			u.Path = trimmedPath + "/chat/completions"
		} else if trimmedPath == "" {
			u.Path = "/v1/chat/completions"
		}
	case ProtocolOpenAIResponses:
		if strings.HasSuffix(trimmedPath, "/responses") {
			// already full endpoint
		} else if strings.HasSuffix(trimmedPath, "/v1") {
			u.Path = trimmedPath + "/responses"
		} else if trimmedPath == "" {
			u.Path = "/v1/responses"
		}
	case ProtocolAnthropicMessages:
		if strings.HasSuffix(trimmedPath, "/messages") {
			// already full endpoint
		} else if strings.HasSuffix(trimmedPath, "/v1") {
			u.Path = trimmedPath + "/messages"
		} else if trimmedPath == "" {
			u.Path = "/v1/messages"
		}
	}
	return u.String(), nil
}

func applyUpstreamHeaders(req *http.Request, protocol string, target UpstreamTarget) {
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "text/event-stream")
	if target.APIKey != "" {
		if target.AuthHeader != "" {
			req.Header.Set(target.AuthHeader, target.APIKey)
		} else if protocol == ProtocolAnthropicMessages {
			req.Header.Set("x-api-key", target.APIKey)
		} else {
			req.Header.Set("Authorization", "Bearer "+target.APIKey)
		}
	}
	if protocol == ProtocolAnthropicMessages {
		req.Header.Set("anthropic-version", defaultAnthropicVersion)
	}
	for k, v := range target.ExtraHeaders {
		if strings.TrimSpace(k) != "" {
			req.Header.Set(k, v)
		}
	}
}

func buildUpstreamChatBody(req ChatRequest, modelOverride string) ([]byte, error) {
	model := req.Model
	if strings.TrimSpace(modelOverride) != "" {
		model = modelOverride
	}

	payload := map[string]any{
		"model":  model,
		"stream": true,
	}

	switch req.Protocol {
	case ProtocolOpenAICompletions:
		payload["messages"] = req.Messages
		payload["stream_options"] = map[string]any{"include_usage": true}
		if req.MaxOutputTokens > 0 {
			payload["max_tokens"] = req.MaxOutputTokens
		}
	case ProtocolOpenAIResponses:
		payload["input"] = req.Messages
		if req.MaxOutputTokens > 0 {
			payload["max_output_tokens"] = req.MaxOutputTokens
		}
	case ProtocolAnthropicMessages:
		var systemParts []string
		nonSystem := make([]json.RawMessage, 0, len(req.Messages))
		for _, rawMsg := range req.Messages {
			var probe struct {
				Role    string          `json:"role"`
				Content json.RawMessage `json:"content"`
			}
			if err := json.Unmarshal(rawMsg, &probe); err == nil && probe.Role == "system" {
				var text string
				if err := json.Unmarshal(probe.Content, &text); err == nil && text != "" {
					systemParts = append(systemParts, text)
					continue
				}
			}
			nonSystem = append(nonSystem, rawMsg)
		}
		payload["messages"] = nonSystem
		if len(req.System) > 0 {
			payload["system"] = req.System
		} else if len(systemParts) > 0 {
			payload["system"] = strings.Join(systemParts, "\n\n")
		}
		maxTok := req.MaxOutputTokens
		if maxTok <= 0 {
			maxTok = defaultAnthropicMaxTok
		}
		payload["max_tokens"] = maxTok
	}

	if len(req.Tools) > 0 {
		payload["tools"] = req.Tools
	}
	if len(req.ToolChoice) > 0 && string(req.ToolChoice) != "null" {
		payload["tool_choice"] = req.ToolChoice
	}
	if req.Temperature != nil {
		payload["temperature"] = *req.Temperature
	}

	return json.Marshal(payload)
}

// protocolTranslator normalizes SSE chunks from OpenAI Completions, OpenAI Responses,
// and Anthropic Messages into unified Yunong SSE events.
type protocolTranslator struct {
	protocol     string
	tokensIn     int
	tokensOut    int
	hasUsage     bool
	finish       string
	emittedTools bool
	pendingTools map[int]*toolAccumulator
}

type toolAccumulator struct {
	index   int
	id      string
	name    string
	argsBuf strings.Builder
	emitted bool
}

type translatedChunk struct {
	deltas    []string
	toolCalls []sseToolCallPayload
}

func newProtocolTranslator(protocol string) *protocolTranslator {
	return &protocolTranslator{
		protocol:     protocol,
		pendingTools: make(map[int]*toolAccumulator),
	}
}

func (t *protocolTranslator) translate(ev SSEEvent) (out translatedChunk, done bool, isError bool) {
	data := strings.TrimSpace(ev.Data)
	if data == "" {
		return out, false, false
	}

	// Universal mid-stream error detection (covers OpenAI {"error": {...}}, Anthropic event: error, etc.).
	if strings.EqualFold(ev.Event, "error") || strings.EqualFold(ev.Event, "response.failed") {
		return out, false, true
	}
	var errProbe struct {
		Error json.RawMessage `json:"error"`
		Type  string          `json:"type"`
	}
	if err := json.Unmarshal([]byte(data), &errProbe); err != nil {
		// Malformed non-JSON data chunk mid-stream is treated as upstream error.
		return out, false, true
	}
	if len(errProbe.Error) > 0 && string(errProbe.Error) != "null" {
		return out, false, true
	}
	if errProbe.Type == "error" || errProbe.Type == "response.failed" {
		return out, false, true
	}

	switch t.protocol {
	case ProtocolOpenAICompletions:
		return t.translateOpenAICompletions([]byte(data))
	case ProtocolOpenAIResponses:
		return t.translateOpenAIResponses(ev.Event, []byte(data))
	case ProtocolAnthropicMessages:
		return t.translateAnthropic(ev.Event, []byte(data))
	default:
		return out, false, true
	}
}

func (t *protocolTranslator) translateOpenAICompletions(raw []byte) (out translatedChunk, done bool, isError bool) {
	var chunk struct {
		Choices []struct {
			Delta struct {
				Content   string `json:"content"`
				ToolCalls []struct {
					Index    int    `json:"index"`
					ID       string `json:"id"`
					Function struct {
						Name      string `json:"name"`
						Arguments string `json:"arguments"`
					} `json:"function"`
				} `json:"tool_calls"`
			} `json:"delta"`
			FinishReason *string `json:"finish_reason"`
		} `json:"choices"`
		Usage *struct {
			PromptTokens     int `json:"prompt_tokens"`
			CompletionTokens int `json:"completion_tokens"`
		} `json:"usage"`
	}
	if err := json.Unmarshal(raw, &chunk); err != nil {
		return out, false, false
	}

	if chunk.Usage != nil {
		t.mergeUsage(chunk.Usage.PromptTokens, chunk.Usage.CompletionTokens)
	}

	for _, choice := range chunk.Choices {
		if choice.Delta.Content != "" {
			out.deltas = append(out.deltas, choice.Delta.Content)
		}
		for _, tc := range choice.Delta.ToolCalls {
			acc := t.getOrCreateTool(tc.Index)
			if tc.ID != "" {
				acc.id = tc.ID
			}
			if tc.Function.Name != "" {
				acc.name = tc.Function.Name
			}
			if tc.Function.Arguments != "" {
				acc.argsBuf.WriteString(tc.Function.Arguments)
			}
		}
		if choice.FinishReason != nil && *choice.FinishReason != "" {
			t.finish = normalizeFinishReason(*choice.FinishReason)
			if t.finish == "tool_calls" {
				out.toolCalls = append(out.toolCalls, t.flushPendingToolCalls()...)
			}
		}
	}

	return out, false, false
}

func (t *protocolTranslator) translateOpenAIResponses(eventName string, raw []byte) (out translatedChunk, done bool, isError bool) {
	var frame struct {
		Type        string `json:"type"`
		Delta       string `json:"delta"`
		OutputIndex int    `json:"output_index"`
		ItemID      string `json:"item_id"`
		Arguments   string `json:"arguments"`
		Item        *struct {
			Type      string `json:"type"`
			ID        string `json:"id"`
			CallID    string `json:"call_id"`
			Name      string `json:"name"`
			Arguments string `json:"arguments"`
		} `json:"item"`
		Response *struct {
			Status            string `json:"status"`
			IncompleteDetails *struct {
				Reason string `json:"reason"`
			} `json:"incomplete_details"`
			Usage *struct {
				InputTokens  int `json:"input_tokens"`
				OutputTokens int `json:"output_tokens"`
			} `json:"usage"`
		} `json:"response"`
	}
	if err := json.Unmarshal(raw, &frame); err != nil {
		return out, false, false
	}

	evType := frame.Type
	if evType == "" {
		evType = eventName
	}

	switch evType {
	case "response.output_text.delta":
		if frame.Delta != "" {
			out.deltas = append(out.deltas, frame.Delta)
		}
	case "response.output_item.added":
		if frame.Item != nil && frame.Item.Type == "function_call" {
			acc := t.getOrCreateTool(frame.OutputIndex)
			if frame.Item.CallID != "" {
				acc.id = frame.Item.CallID
			} else if frame.Item.ID != "" {
				acc.id = frame.Item.ID
			}
			if frame.Item.Name != "" {
				acc.name = frame.Item.Name
			}
			if frame.Item.Arguments != "" {
				acc.argsBuf.WriteString(frame.Item.Arguments)
			}
		}
	case "response.function_call_arguments.delta":
		if frame.Delta != "" {
			acc := t.getOrCreateTool(frame.OutputIndex)
			if acc.id == "" && frame.ItemID != "" {
				acc.id = frame.ItemID
			}
			acc.argsBuf.WriteString(frame.Delta)
		}
	case "response.function_call_arguments.done":
		acc := t.getOrCreateTool(frame.OutputIndex)
		if frame.Arguments != "" && acc.argsBuf.Len() == 0 {
			acc.argsBuf.WriteString(frame.Arguments)
		}
		if tc, ok := t.emitTool(acc); ok {
			out.toolCalls = append(out.toolCalls, tc)
		}
	case "response.output_item.done":
		if frame.Item != nil && frame.Item.Type == "function_call" {
			acc := t.getOrCreateTool(frame.OutputIndex)
			if acc.id == "" {
				if frame.Item.CallID != "" {
					acc.id = frame.Item.CallID
				} else {
					acc.id = frame.Item.ID
				}
			}
			if acc.name == "" {
				acc.name = frame.Item.Name
			}
			if acc.argsBuf.Len() == 0 && frame.Item.Arguments != "" {
				acc.argsBuf.WriteString(frame.Item.Arguments)
			}
			if tc, ok := t.emitTool(acc); ok {
				out.toolCalls = append(out.toolCalls, tc)
			}
		}
	case "response.completed", "response.incomplete":
		if frame.Response != nil {
			if frame.Response.Usage != nil {
				t.mergeUsage(frame.Response.Usage.InputTokens, frame.Response.Usage.OutputTokens)
			}
			if frame.Response.IncompleteDetails != nil && frame.Response.IncompleteDetails.Reason == "max_output_tokens" {
				t.finish = "length"
			}
		}
		out.toolCalls = append(out.toolCalls, t.flushPendingToolCalls()...)
		if t.finish == "" {
			if t.emittedTools {
				t.finish = "tool_calls"
			} else {
				t.finish = "stop"
			}
		}
		return out, true, false
	}
	return out, false, false
}

func (t *protocolTranslator) translateAnthropic(eventName string, raw []byte) (out translatedChunk, done bool, isError bool) {
	var frame struct {
		Type    string `json:"type"`
		Index   int    `json:"index"`
		Message *struct {
			Usage *struct {
				InputTokens  int `json:"input_tokens"`
				OutputTokens int `json:"output_tokens"`
			} `json:"usage"`
		} `json:"message"`
		ContentBlock *struct {
			Type  string          `json:"type"`
			ID    string          `json:"id"`
			Name  string          `json:"name"`
			Input json.RawMessage `json:"input"`
		} `json:"content_block"`
		Delta *struct {
			Type        string `json:"type"`
			Text        string `json:"text"`
			PartialJSON string `json:"partial_json"`
			StopReason  string `json:"stop_reason"`
		} `json:"delta"`
		Usage *struct {
			InputTokens  int `json:"input_tokens"`
			OutputTokens int `json:"output_tokens"`
		} `json:"usage"`
	}
	if err := json.Unmarshal(raw, &frame); err != nil {
		return out, false, false
	}

	evType := frame.Type
	if evType == "" {
		evType = eventName
	}

	switch evType {
	case "message_start":
		if frame.Message != nil && frame.Message.Usage != nil {
			t.mergeUsage(frame.Message.Usage.InputTokens, frame.Message.Usage.OutputTokens)
		}
	case "content_block_start":
		if frame.ContentBlock != nil && frame.ContentBlock.Type == "tool_use" {
			acc := t.getOrCreateTool(frame.Index)
			acc.id = frame.ContentBlock.ID
			acc.name = frame.ContentBlock.Name
			if len(frame.ContentBlock.Input) > 0 && string(frame.ContentBlock.Input) != "{}" && string(frame.ContentBlock.Input) != "null" {
				acc.argsBuf.Write(frame.ContentBlock.Input)
			}
		}
	case "content_block_delta":
		if frame.Delta != nil {
			switch frame.Delta.Type {
			case "text_delta":
				if frame.Delta.Text != "" {
					out.deltas = append(out.deltas, frame.Delta.Text)
				}
			case "input_json_delta":
				if frame.Delta.PartialJSON != "" {
					acc := t.getOrCreateTool(frame.Index)
					acc.argsBuf.WriteString(frame.Delta.PartialJSON)
				}
			}
		}
	case "content_block_stop":
		if acc, ok := t.pendingTools[frame.Index]; ok {
			if tc, emitted := t.emitTool(acc); emitted {
				out.toolCalls = append(out.toolCalls, tc)
			}
		}
	case "message_delta":
		if frame.Usage != nil {
			t.mergeUsage(frame.Usage.InputTokens, frame.Usage.OutputTokens)
		}
		if frame.Delta != nil && frame.Delta.StopReason != "" {
			t.finish = normalizeFinishReason(frame.Delta.StopReason)
		}
	case "message_stop":
		out.toolCalls = append(out.toolCalls, t.flushPendingToolCalls()...)
		return out, true, false
	}
	return out, false, false
}

func (t *protocolTranslator) getOrCreateTool(idx int) *toolAccumulator {
	acc, ok := t.pendingTools[idx]
	if !ok {
		acc = &toolAccumulator{index: idx}
		t.pendingTools[idx] = acc
	}
	return acc
}

func (t *protocolTranslator) emitTool(acc *toolAccumulator) (sseToolCallPayload, bool) {
	if acc == nil || acc.emitted || acc.name == "" {
		return sseToolCallPayload{}, false
	}
	acc.emitted = true
	t.emittedTools = true

	rawArgs := strings.TrimSpace(acc.argsBuf.String())
	var argsJSON json.RawMessage
	if rawArgs == "" {
		argsJSON = json.RawMessage(`{}`)
	} else if json.Valid([]byte(rawArgs)) {
		argsJSON = json.RawMessage(rawArgs)
	} else {
		quoted, _ := json.Marshal(rawArgs)
		argsJSON = json.RawMessage(quoted)
	}

	idx := acc.index
	return sseToolCallPayload{
		ID:        acc.id,
		Name:      acc.name,
		Arguments: argsJSON,
		Index:     &idx,
	}, true
}

func (t *protocolTranslator) flushPendingToolCalls() []sseToolCallPayload {
	if len(t.pendingTools) == 0 {
		return nil
	}
	indices := make([]int, 0, len(t.pendingTools))
	for idx := range t.pendingTools {
		indices = append(indices, idx)
	}
	sort.Ints(indices)

	var out []sseToolCallPayload
	for _, idx := range indices {
		if tc, ok := t.emitTool(t.pendingTools[idx]); ok {
			out = append(out, tc)
		}
	}
	return out
}

func (t *protocolTranslator) mergeUsage(in, out int) {
	if in > 0 || out > 0 {
		t.hasUsage = true
	}
	if in > t.tokensIn {
		t.tokensIn = in
	}
	if out > t.tokensOut {
		t.tokensOut = out
	}
}

func (t *protocolTranslator) finalizeUsage(estimatedInput, outputRunes int) (tokensIn, tokensOut int, estimated bool) {
	if t.hasUsage {
		return t.tokensIn, t.tokensOut, false
	}
	estOut := 0
	if outputRunes > 0 {
		estOut = (outputRunes + 3) / 4
		if estOut < 1 {
			estOut = 1
		}
	}
	if estimatedInput < 0 {
		estimatedInput = 0
	}
	return estimatedInput, estOut, true
}

func (t *protocolTranslator) finishReason() string {
	if t.finish != "" {
		return t.finish
	}
	if t.emittedTools {
		return "tool_calls"
	}
	return "stop"
}

func normalizeFinishReason(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "stop", "end_turn", "stop_sequence", "completed":
		return "stop"
	case "length", "max_tokens", "max_output_tokens":
		return "length"
	case "tool_calls", "tool_use", "function_call":
		return "tool_calls"
	default:
		return "stop"
	}
}

func resetTimer(t *time.Timer, d time.Duration) {
	if !t.Stop() {
		select {
		case <-t.C:
		default:
		}
	}
	t.Reset(d)
}

func minDuration(a, b time.Duration) time.Duration {
	if a <= 0 {
		return b
	}
	if a < b {
		return a
	}
	return b
}

func isTimeoutErr(err error) bool {
	if errors.Is(err, context.DeadlineExceeded) {
		return true
	}
	var urlErr *url.Error
	if errors.As(err, &urlErr) && urlErr.Timeout() {
		return true
	}
	type timeouter interface {
		Timeout() bool
	}
	var te timeouter
	return errors.As(err, &te) && te.Timeout()
}
