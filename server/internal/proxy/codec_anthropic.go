package proxy

import (
	"encoding/json"
	"net/http"
	"strings"
)

// anthropicMessagesCodec implements ChatProtocolCodec for Anthropic Messages API.
type anthropicMessagesCodec struct{}

func (anthropicMessagesCodec) Protocol() string   { return ProtocolAnthropicMessages }
func (anthropicMessagesCodec) Kind() UpstreamKind { return UpstreamAnthropicMessages }

func (anthropicMessagesCodec) ResolveEndpoint(baseURL, _ string) (string, error) {
	u, err := parseHTTPBaseURL(baseURL)
	if err != nil {
		return "", err
	}
	trimmedPath := strings.TrimRight(u.Path, "/")
	if strings.HasSuffix(trimmedPath, "/messages") {
		// already full endpoint
	} else if strings.HasSuffix(trimmedPath, "/v1") {
		u.Path = trimmedPath + "/messages"
	} else if trimmedPath == "" {
		u.Path = "/v1/messages"
	}
	return u.String(), nil
}

func (anthropicMessagesCodec) ApplyHeaders(req *http.Request, target UpstreamTarget) {
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "text/event-stream")
	if target.APIKey != "" {
		if target.AuthHeader != "" {
			req.Header.Set(target.AuthHeader, target.APIKey)
		} else {
			req.Header.Set("x-api-key", target.APIKey)
		}
	}
	req.Header.Set("anthropic-version", defaultAnthropicVersion)
	applyExtraHeaders(req, target.ExtraHeaders)
}

func (anthropicMessagesCodec) BuildBody(req ChatRequest, model string) ([]byte, error) {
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

	maxTok := req.MaxOutputTokens
	if maxTok <= 0 {
		maxTok = defaultAnthropicMaxTok
	}

	payload := map[string]any{
		"model":      model,
		"stream":     true,
		"messages":   nonSystem,
		"max_tokens": maxTok,
	}
	if len(req.System) > 0 {
		payload["system"] = req.System
	} else if len(systemParts) > 0 {
		payload["system"] = strings.Join(systemParts, "\n\n")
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

func (anthropicMessagesCodec) NewStreamParser() StreamParser {
	return &anthropicStreamParser{streamParserBase: newStreamParserBase()}
}

type anthropicStreamParser struct {
	streamParserBase
}

func (p *anthropicStreamParser) Feed(ev SSEEvent) (out translatedChunk, done bool, isError bool) {
	data, skip, isErr := checkSSEErrorFrame(ev)
	if isErr {
		return out, false, true
	}
	if skip {
		return out, false, false
	}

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
	if err := json.Unmarshal([]byte(data), &frame); err != nil {
		return out, false, false
	}

	evType := frame.Type
	if evType == "" {
		evType = ev.Event
	}

	switch evType {
	case "message_start":
		if frame.Message != nil && frame.Message.Usage != nil {
			p.mergeUsage(frame.Message.Usage.InputTokens, frame.Message.Usage.OutputTokens)
		}
	case "content_block_start":
		if frame.ContentBlock != nil && frame.ContentBlock.Type == "tool_use" {
			acc := p.getOrCreateTool(frame.Index)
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
					acc := p.getOrCreateTool(frame.Index)
					acc.argsBuf.WriteString(frame.Delta.PartialJSON)
				}
			}
		}
	case "content_block_stop":
		if acc, ok := p.pendingTools[frame.Index]; ok {
			if tc, emitted := p.emitTool(acc); emitted {
				out.toolCalls = append(out.toolCalls, tc)
			}
		}
	case "message_delta":
		if frame.Usage != nil {
			p.mergeUsage(frame.Usage.InputTokens, frame.Usage.OutputTokens)
		}
		if frame.Delta != nil && frame.Delta.StopReason != "" {
			p.finish = normalizeFinishReason(frame.Delta.StopReason)
		}
	case "message_stop":
		out.toolCalls = append(out.toolCalls, p.FlushPendingToolCalls()...)
		return out, true, false
	}
	return out, false, false
}
