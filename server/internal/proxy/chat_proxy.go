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
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/window-of-ynau/yunong/server/internal/ssrf"
)

const (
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
	if _, ok := LookupChatCodec(r.Protocol); !ok {
		return &ProxyError{Status: http.StatusUnprocessableEntity, Code: ErrCodeValidation, Message: "不支持的协议类型"}
	}
	if len(r.Messages) == 0 {
		return &ProxyError{Status: http.StatusUnprocessableEntity, Code: ErrCodeValidation, Message: "messages 不能为空"}
	}
	return nil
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

// ChatProxyConfig controls upstream pool/resolver, timeouts, SSRF policy, and callbacks for ChatProxy.
type ChatProxyConfig struct {
	Pool              UpstreamPool     // preferred; if nil, wraps Resolver via ResolverAsPool
	Resolver          UpstreamResolver // legacy backwards-compatible chat resolver
	HTTPClient        *http.Client     // optional; defaults to ssrf.NewSafeHTTPClient
	AllowPrivate      bool             // ONLY for local E2E mock upstreams; false in production
	UserAgent         string           // optional User-Agent applied if not already set on request
	SendSessionHeader bool             // when true, sends X-Magpie-Session and X-Request-ID upstream
	MaxAttempts       int              // pre-header failover attempts, clamped to [1, 4] (default 1)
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

// ChatProxy proxies LLM streaming requests across all registered chat protocols
// and emits Yunong's unified SSE contract.
type ChatProxy struct {
	cfg    ChatProxyConfig
	pool   UpstreamPool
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
	cfg.MaxAttempts = clampMaxAttempts(cfg.MaxAttempts)

	pool := cfg.Pool
	if pool == nil && cfg.Resolver != nil {
		pool = ResolverAsPool(cfg.Resolver)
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
		pool:   pool,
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
	codec, ok := LookupChatCodec(req.Protocol)
	if !ok {
		return &ProxyError{Status: http.StatusUnprocessableEntity, Code: ErrCodeValidation, Message: "不支持的协议类型"}
	}
	if p.pool == nil {
		p.recordAudit(ctx, params, "error", "upstream_unconfigured")
		return &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}
	}

	var (
		attemptRes *chatAttemptResult
		lastErr    *ProxyError
	)
	maxAttempts := clampMaxAttempts(p.cfg.MaxAttempts)
	for attempt := 1; attempt <= maxAttempts; attempt++ {
		if ctx.Err() != nil {
			if lastErr != nil {
				return lastErr
			}
			p.recordAudit(ctx, params, "error", "client_canceled")
			return &ProxyError{Status: 499, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}
		}
		res, perr, retryable := p.openUpstreamAttempt(ctx, codec, req, params, attempt)
		if perr == nil {
			attemptRes = res
			break
		}
		lastErr = perr
		if !retryable || attempt >= maxAttempts || ctx.Err() != nil {
			return lastErr
		}
	}
	if attemptRes == nil {
		return lastErr
	}

	resp := attemptRes.resp
	upCtx := attemptRes.upCtx
	cancelUp := attemptRes.cancelUp
	report := attemptRes.report

	// Commit SSE headers and emit `event: meta` as the guaranteed FIRST event.
	// Once headers are written, NEVER retry.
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
		cancelUp()
		_ = resp.Body.Close()
		report(UpstreamOutcome{
			Success:    false,
			StatusCode: resp.StatusCode,
			Retryable:  false,
			ErrReason:  "downstream_write_error",
		})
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

	parser := codec.NewStreamParser()
	firstEventSeen := false
	var outputTextLen int

	releaseBeforeTerminal := func() {
		if params.OnBeforeTerminal != nil {
			params.OnBeforeTerminal()
		}
	}

	emitCompletion := func() {
		for _, tc := range parser.FlushPendingToolCalls() {
			if err := sseWriter.WriteEvent("tool_call", tc); err != nil {
				report(UpstreamOutcome{
					Success:    false,
					StatusCode: resp.StatusCode,
					Retryable:  false,
					ErrReason:  "downstream_write_error",
				})
				return
			}
		}
		tokensIn, tokensOut, estimated := parser.FinalizeUsage(req.EstimatedInputTokens, outputTextLen)
		if err := sseWriter.WriteEvent("usage", sseUsagePayload{
			TokensIn:  tokensIn,
			TokensOut: tokensOut,
			Estimated: estimated,
		}); err != nil {
			report(UpstreamOutcome{
				Success:    false,
				StatusCode: resp.StatusCode,
				Retryable:  false,
				ErrReason:  "downstream_write_error",
			})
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
		report(UpstreamOutcome{Success: true, StatusCode: resp.StatusCode})
		releaseBeforeTerminal()
		finishReason := parser.FinishReason()
		_ = sseWriter.WriteEvent("done", sseDonePayload{Finish: finishReason})
	}

	for {
		select {
		case <-ctx.Done():
			report(UpstreamOutcome{Success: false, StatusCode: 499, Retryable: false, ErrReason: "client_canceled"})
			return nil

		case <-heartbeatC:
			// Keepalive comment ONLY; MUST NOT reset deadlineTimer!
			if err := sseWriter.WriteKeepalive(); err != nil {
				report(UpstreamOutcome{
					Success:    false,
					StatusCode: resp.StatusCode,
					Retryable:  false,
					ErrReason:  "downstream_write_error",
				})
				return nil
			}

		case <-deadlineTimer.C:
			reason := "upstream_idle_timeout"
			if !firstEventSeen {
				reason = "upstream_first_event_timeout"
			}
			report(UpstreamOutcome{
				Success:    false,
				StatusCode: http.StatusGatewayTimeout,
				Retryable:  true,
				ErrReason:  reason,
			})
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
				report(UpstreamOutcome{
					Success:    false,
					StatusCode: resp.StatusCode,
					Retryable:  true,
					ErrReason:  "upstream_stream_read_error",
				})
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

			out, done, streamErr := parser.Feed(res.ev)
			if streamErr {
				// Terminal sanitized error; NEVER emit `done`, NEVER leak upstream text.
				report(UpstreamOutcome{
					Success:    false,
					StatusCode: resp.StatusCode,
					Retryable:  false,
					ErrReason:  "upstream_stream_error",
				})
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
					report(UpstreamOutcome{
						Success:    false,
						StatusCode: resp.StatusCode,
						Retryable:  false,
						ErrReason:  "downstream_write_error",
					})
					return nil
				}
			}
			for _, tc := range out.toolCalls {
				if err := sseWriter.WriteEvent("tool_call", tc); err != nil {
					report(UpstreamOutcome{
						Success:    false,
						StatusCode: resp.StatusCode,
						Retryable:  false,
						ErrReason:  "downstream_write_error",
					})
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

type chatAttemptResult struct {
	resp     *http.Response
	upCtx    context.Context
	cancelUp context.CancelFunc
	report   func(UpstreamOutcome)
}

func (p *ChatProxy) openUpstreamAttempt(
	ctx context.Context,
	codec ChatProtocolCodec,
	req ChatRequest,
	params StreamParams,
	attempt int,
) (*chatAttemptResult, *ProxyError, bool) {
	lease, err := p.pool.Acquire(ctx, UpstreamRequest{
		Kind:      codec.Kind(),
		Protocol:  codec.Protocol(),
		Model:     req.Model,
		Attempt:   attempt,
		SessionID: req.SessionID,
		RequestID: params.RequestID,
	})
	if err != nil {
		p.recordAudit(ctx, params, "error", "upstream_resolve_failed")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}, false
	}

	start := time.Now()
	var reportOnce sync.Once
	report := func(outcome UpstreamOutcome) {
		reportOnce.Do(func() {
			outcome.Latency = time.Since(start)
			lease.ReportOutcome(outcome)
		})
	}

	target := lease.Target
	effectiveModel := req.Model
	if m := strings.TrimSpace(target.UpstreamModel); m != "" {
		effectiveModel = m
	}

	endpointURL, err := codec.ResolveEndpoint(target.URL, effectiveModel)
	if err == nil {
		_, err = ssrf.ValidateURL(endpointURL, p.cfg.AllowPrivate)
	}
	if err != nil {
		report(UpstreamOutcome{Success: false, Retryable: false, ErrReason: "upstream_invalid_url"})
		p.recordAudit(ctx, params, "error", "upstream_invalid_url")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}, false
	}

	bodyBytes, err := codec.BuildBody(req, effectiveModel)
	if err != nil {
		report(UpstreamOutcome{Success: false, Retryable: false, ErrReason: "upstream_encode_failed"})
		p.recordAudit(ctx, params, "error", "upstream_encode_failed")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}, false
	}

	upCtx, cancelUp := context.WithCancel(ctx)
	upReq, err := http.NewRequestWithContext(upCtx, http.MethodPost, endpointURL, bytes.NewReader(bodyBytes))
	if err != nil {
		cancelUp()
		report(UpstreamOutcome{Success: false, Retryable: false, ErrReason: "upstream_request_build_failed"})
		p.recordAudit(ctx, params, "error", "upstream_request_build_failed")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}, false
	}
	codec.ApplyHeaders(upReq, target)
	applyUserAgentHeader(upReq, p.cfg.UserAgent)
	if p.cfg.SendSessionHeader {
		if sid := sanitizeHeaderValue(req.SessionID); sid != "" {
			upReq.Header.Set("X-Magpie-Session", sid)
		}
		if rid := sanitizeHeaderValue(params.RequestID); rid != "" {
			upReq.Header.Set("X-Request-ID", rid)
		}
	}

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
		cancelUp()
		report(UpstreamOutcome{
			Success:    false,
			StatusCode: http.StatusGatewayTimeout,
			Retryable:  true,
			ErrReason:  "upstream_open_timeout",
		})
		p.recordAudit(ctx, params, "error", "upstream_open_timeout")
		return nil, &ProxyError{Status: http.StatusGatewayTimeout, Code: ErrCodeUpstreamTimeout, Message: PublicMsgUpstreamTimeout}, true
	}
	if err != nil {
		cancelUp()
		if ctx.Err() != nil {
			report(UpstreamOutcome{Success: false, StatusCode: 499, Retryable: false, ErrReason: "client_canceled"})
			p.recordAudit(ctx, params, "error", "client_canceled")
			return nil, &ProxyError{Status: 499, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}, false
		}
		if isTimeoutErr(err) {
			report(UpstreamOutcome{
				Success:    false,
				StatusCode: http.StatusGatewayTimeout,
				Retryable:  true,
				ErrReason:  "upstream_open_timeout",
			})
			p.recordAudit(ctx, params, "error", "upstream_open_timeout")
			return nil, &ProxyError{Status: http.StatusGatewayTimeout, Code: ErrCodeUpstreamTimeout, Message: PublicMsgUpstreamTimeout}, true
		}
		report(UpstreamOutcome{Success: false, Retryable: true, ErrReason: "upstream_connect_error"})
		p.recordAudit(ctx, params, "error", "upstream_connect_error")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}, true
	}

	servedProvider, servedModel := extractMagpieAttribution(resp)
	reportWithAttribution := func(outcome UpstreamOutcome) {
		if outcome.ServedProvider == "" {
			outcome.ServedProvider = servedProvider
		}
		if outcome.ServedModel == "" {
			outcome.ServedModel = servedModel
		}
		report(outcome)
	}

	// Validate upstream HTTP status BEFORE committing SSE response headers.
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		_ = resp.Body.Close()
		cancelUp()
		reason := fmt.Sprintf("upstream_http_%d", resp.StatusCode)
		retryable := isRetryableStatus(resp.StatusCode)
		reportWithAttribution(UpstreamOutcome{
			Success:    false,
			StatusCode: resp.StatusCode,
			Retryable:  retryable,
			ErrReason:  reason,
		})
		p.recordAudit(ctx, params, "error", reason)
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}, retryable
	}

	// Validate upstream Content-Type is text/event-stream (blocks SSO/captive-portal HTML hijacks).
	contentType := strings.ToLower(resp.Header.Get("Content-Type"))
	if !strings.Contains(contentType, "text/event-stream") {
		_ = resp.Body.Close()
		cancelUp()
		reportWithAttribution(UpstreamOutcome{
			Success:    false,
			StatusCode: resp.StatusCode,
			Retryable:  false,
			ErrReason:  "upstream_non_sse",
		})
		p.recordAudit(ctx, params, "error", "upstream_non_sse")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgUpstreamError}, false
	}

	return &chatAttemptResult{
		resp:     resp,
		upCtx:    upCtx,
		cancelUp: cancelUp,
		report:   reportWithAttribution,
	}, nil, false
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
