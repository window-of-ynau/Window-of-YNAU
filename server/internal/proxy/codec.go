package proxy

import (
	"encoding/json"
	"net/http"
	"net/url"
	"sort"
	"strings"
	"sync"

	"github.com/window-of-ynau/yunong/server/internal/ssrf"
)

const (
	ProtocolOpenAICompletions = "openai_completions"
	ProtocolOpenAIResponses   = "openai_responses"
	ProtocolAnthropicMessages = "anthropic_messages"
	ProtocolGeminiGenerate    = "gemini_generate"
)

// ChatProtocolCodec encapsulates protocol-specific endpoint resolution, headers,
// request body serialization, and SSE stream parsing for a chat LLM protocol.
type ChatProtocolCodec interface {
	Protocol() string
	Kind() UpstreamKind
	ResolveEndpoint(baseURL, model string) (string, error)
	ApplyHeaders(req *http.Request, target UpstreamTarget)
	BuildBody(req ChatRequest, model string) ([]byte, error)
	NewStreamParser() StreamParser
}

// StreamParser translates upstream protocol-specific SSE events into unified
// Yunong SSE deltas, tool calls, usage counts, and finish reasons.
type StreamParser interface {
	Feed(ev SSEEvent) (out translatedChunk, done bool, isError bool)
	FlushPendingToolCalls() []sseToolCallPayload
	FinalizeUsage(estimatedIn, outputTextLen int) (tokensIn, tokensOut int, estimated bool)
	FinishReason() string
}

var (
	chatCodecMu       sync.RWMutex
	chatCodecRegistry = map[string]ChatProtocolCodec{
		ProtocolOpenAICompletions: openAICompletionsCodec{},
		ProtocolOpenAIResponses:   openAIResponsesCodec{},
		ProtocolAnthropicMessages: anthropicMessagesCodec{},
		ProtocolGeminiGenerate:    geminiGenerateCodec{},
	}
)

// LookupChatCodec returns the registered ChatProtocolCodec for protocol.
func LookupChatCodec(protocol string) (ChatProtocolCodec, bool) {
	chatCodecMu.RLock()
	defer chatCodecMu.RUnlock()
	c, ok := chatCodecRegistry[protocol]
	return c, ok
}

// RegisterChatCodec registers or replaces a ChatProtocolCodec in the global registry.
func RegisterChatCodec(codec ChatProtocolCodec) {
	if codec == nil || strings.TrimSpace(codec.Protocol()) == "" {
		return
	}
	chatCodecMu.Lock()
	defer chatCodecMu.Unlock()
	chatCodecRegistry[codec.Protocol()] = codec
}

type translatedChunk struct {
	deltas    []string
	toolCalls []sseToolCallPayload
}

type toolAccumulator struct {
	index   int
	id      string
	name    string
	argsBuf strings.Builder
	emitted bool
}

// streamParserBase provides shared tool-call accumulation, usage tracking,
// and finish-reason accounting across chat protocol parsers.
type streamParserBase struct {
	tokensIn     int
	tokensOut    int
	hasUsage     bool
	finish       string
	emittedTools bool
	pendingTools map[int]*toolAccumulator
}

func newStreamParserBase() streamParserBase {
	return streamParserBase{
		pendingTools: make(map[int]*toolAccumulator),
	}
}

func (b *streamParserBase) getOrCreateTool(idx int) *toolAccumulator {
	acc, ok := b.pendingTools[idx]
	if !ok {
		acc = &toolAccumulator{index: idx}
		b.pendingTools[idx] = acc
	}
	return acc
}

func (b *streamParserBase) emitTool(acc *toolAccumulator) (sseToolCallPayload, bool) {
	if acc == nil || acc.emitted || acc.name == "" {
		return sseToolCallPayload{}, false
	}
	acc.emitted = true
	b.emittedTools = true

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

func (b *streamParserBase) FlushPendingToolCalls() []sseToolCallPayload {
	if len(b.pendingTools) == 0 {
		return nil
	}
	indices := make([]int, 0, len(b.pendingTools))
	for idx := range b.pendingTools {
		indices = append(indices, idx)
	}
	sort.Ints(indices)

	var out []sseToolCallPayload
	for _, idx := range indices {
		if tc, ok := b.emitTool(b.pendingTools[idx]); ok {
			out = append(out, tc)
		}
	}
	return out
}

func (b *streamParserBase) mergeUsage(in, out int) {
	if in > 0 || out > 0 {
		b.hasUsage = true
	}
	if in > b.tokensIn {
		b.tokensIn = in
	}
	if out > b.tokensOut {
		b.tokensOut = out
	}
}

func (b *streamParserBase) FinalizeUsage(estimatedInput, outputRunes int) (tokensIn, tokensOut int, estimated bool) {
	if b.hasUsage {
		return b.tokensIn, b.tokensOut, false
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

func (b *streamParserBase) FinishReason() string {
	if b.finish != "" {
		return b.finish
	}
	if b.emittedTools {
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

// checkSSEErrorFrame performs universal mid-stream error detection across protocols
// (event: error, response.failed, non-JSON payload, or JSON error envelopes).
func checkSSEErrorFrame(ev SSEEvent) (data string, skip bool, isError bool) {
	data = strings.TrimSpace(ev.Data)
	if data == "" {
		return "", true, false
	}
	if strings.EqualFold(ev.Event, "error") || strings.EqualFold(ev.Event, "response.failed") {
		return "", false, true
	}

	var errProbe struct {
		Error json.RawMessage `json:"error"`
		Type  string          `json:"type"`
	}
	if err := json.Unmarshal([]byte(data), &errProbe); err != nil {
		// Also check array-wrapped error envelopes (e.g. Gemini REST error array).
		var arrProbe []struct {
			Error json.RawMessage `json:"error"`
		}
		if arrErr := json.Unmarshal([]byte(data), &arrProbe); arrErr == nil && len(arrProbe) > 0 {
			for _, item := range arrProbe {
				if len(item.Error) > 0 && string(item.Error) != "null" {
					return "", false, true
				}
			}
			return data, false, false
		}
		// Malformed non-JSON data chunk mid-stream is treated as upstream error.
		return "", false, true
	}
	if len(errProbe.Error) > 0 && string(errProbe.Error) != "null" {
		return "", false, true
	}
	if errProbe.Type == "error" || errProbe.Type == "response.failed" {
		return "", false, true
	}
	return data, false, false
}

func parseHTTPBaseURL(rawURL string) (*url.URL, error) {
	u, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil || u == nil {
		return nil, ssrf.ErrInvalidURL
	}
	scheme := strings.ToLower(u.Scheme)
	if (scheme != "http" && scheme != "https") || u.Hostname() == "" {
		return nil, ssrf.ErrInvalidURL
	}
	return u, nil
}

func applyExtraHeaders(req *http.Request, extra map[string]string) {
	for k, v := range extra {
		if strings.TrimSpace(k) != "" {
			req.Header.Set(k, v)
		}
	}
}
