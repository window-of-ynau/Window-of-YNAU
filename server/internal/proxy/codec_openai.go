package proxy

import (
	"encoding/json"
	"net/http"
	"strings"
)

// openAICompletionsCodec implements ChatProtocolCodec for OpenAI Chat Completions.
type openAICompletionsCodec struct{}

func (openAICompletionsCodec) Protocol() string   { return ProtocolOpenAICompletions }
func (openAICompletionsCodec) Kind() UpstreamKind { return UpstreamChatCompletions }

func (openAICompletionsCodec) ResolveEndpoint(baseURL, _ string) (string, error) {
	u, err := parseHTTPBaseURL(baseURL)
	if err != nil {
		return "", err
	}
	trimmedPath := strings.TrimRight(u.Path, "/")
	if strings.HasSuffix(trimmedPath, "/chat/completions") {
		// already full endpoint
	} else if strings.HasSuffix(trimmedPath, "/v1") {
		u.Path = trimmedPath + "/chat/completions"
	} else if trimmedPath == "" {
		u.Path = "/v1/chat/completions"
	}
	return u.String(), nil
}

func (openAICompletionsCodec) ApplyHeaders(req *http.Request, target UpstreamTarget) {
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "text/event-stream")
	if target.APIKey != "" {
		if target.AuthHeader != "" {
			req.Header.Set(target.AuthHeader, target.APIKey)
		} else {
			req.Header.Set("Authorization", "Bearer "+target.APIKey)
		}
	}
	applyExtraHeaders(req, target.ExtraHeaders)
}

func (openAICompletionsCodec) BuildBody(req ChatRequest, model string) ([]byte, error) {
	payload := map[string]any{
		"model":          model,
		"stream":         true,
		"messages":       req.Messages,
		"stream_options": map[string]any{"include_usage": true},
	}
	if req.MaxOutputTokens > 0 {
		payload["max_tokens"] = req.MaxOutputTokens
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

func (openAICompletionsCodec) NewStreamParser() StreamParser {
	return &openAICompletionsParser{streamParserBase: newStreamParserBase()}
}

type openAICompletionsParser struct {
	streamParserBase
}

func (p *openAICompletionsParser) Feed(ev SSEEvent) (out translatedChunk, done bool, isError bool) {
	data, skip, isErr := checkSSEErrorFrame(ev)
	if isErr {
		return out, false, true
	}
	if skip {
		return out, false, false
	}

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
	if err := json.Unmarshal([]byte(data), &chunk); err != nil {
		return out, false, false
	}

	if chunk.Usage != nil {
		p.mergeUsage(chunk.Usage.PromptTokens, chunk.Usage.CompletionTokens)
	}

	for _, choice := range chunk.Choices {
		if choice.Delta.Content != "" {
			out.deltas = append(out.deltas, choice.Delta.Content)
		}
		for _, tc := range choice.Delta.ToolCalls {
			acc := p.getOrCreateTool(tc.Index)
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
			p.finish = normalizeFinishReason(*choice.FinishReason)
			if p.finish == "tool_calls" {
				out.toolCalls = append(out.toolCalls, p.FlushPendingToolCalls()...)
			}
		}
	}

	return out, false, false
}

// openAIResponsesCodec implements ChatProtocolCodec for OpenAI Responses API.
type openAIResponsesCodec struct{}

func (openAIResponsesCodec) Protocol() string   { return ProtocolOpenAIResponses }
func (openAIResponsesCodec) Kind() UpstreamKind { return UpstreamChatResponses }

func (openAIResponsesCodec) ResolveEndpoint(baseURL, _ string) (string, error) {
	u, err := parseHTTPBaseURL(baseURL)
	if err != nil {
		return "", err
	}
	trimmedPath := strings.TrimRight(u.Path, "/")
	if strings.HasSuffix(trimmedPath, "/responses") {
		// already full endpoint
	} else if strings.HasSuffix(trimmedPath, "/v1") {
		u.Path = trimmedPath + "/responses"
	} else if trimmedPath == "" {
		u.Path = "/v1/responses"
	}
	return u.String(), nil
}

func (openAIResponsesCodec) ApplyHeaders(req *http.Request, target UpstreamTarget) {
	openAICompletionsCodec{}.ApplyHeaders(req, target)
}

func (openAIResponsesCodec) BuildBody(req ChatRequest, model string) ([]byte, error) {
	payload := map[string]any{
		"model":  model,
		"stream": true,
		"input":  req.Messages,
	}
	if req.MaxOutputTokens > 0 {
		payload["max_output_tokens"] = req.MaxOutputTokens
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

func (openAIResponsesCodec) NewStreamParser() StreamParser {
	return &openAIResponsesParser{streamParserBase: newStreamParserBase()}
}

type openAIResponsesParser struct {
	streamParserBase
}

func (p *openAIResponsesParser) Feed(ev SSEEvent) (out translatedChunk, done bool, isError bool) {
	data, skip, isErr := checkSSEErrorFrame(ev)
	if isErr {
		return out, false, true
	}
	if skip {
		return out, false, false
	}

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
	if err := json.Unmarshal([]byte(data), &frame); err != nil {
		return out, false, false
	}

	evType := frame.Type
	if evType == "" {
		evType = ev.Event
	}

	switch evType {
	case "response.output_text.delta":
		if frame.Delta != "" {
			out.deltas = append(out.deltas, frame.Delta)
		}
	case "response.output_item.added":
		if frame.Item != nil && frame.Item.Type == "function_call" {
			acc := p.getOrCreateTool(frame.OutputIndex)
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
			acc := p.getOrCreateTool(frame.OutputIndex)
			if acc.id == "" && frame.ItemID != "" {
				acc.id = frame.ItemID
			}
			acc.argsBuf.WriteString(frame.Delta)
		}
	case "response.function_call_arguments.done":
		acc := p.getOrCreateTool(frame.OutputIndex)
		if frame.Arguments != "" && acc.argsBuf.Len() == 0 {
			acc.argsBuf.WriteString(frame.Arguments)
		}
		if tc, ok := p.emitTool(acc); ok {
			out.toolCalls = append(out.toolCalls, tc)
		}
	case "response.output_item.done":
		if frame.Item != nil && frame.Item.Type == "function_call" {
			acc := p.getOrCreateTool(frame.OutputIndex)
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
			if tc, ok := p.emitTool(acc); ok {
				out.toolCalls = append(out.toolCalls, tc)
			}
		}
	case "response.completed", "response.incomplete":
		if frame.Response != nil {
			if frame.Response.Usage != nil {
				p.mergeUsage(frame.Response.Usage.InputTokens, frame.Response.Usage.OutputTokens)
			}
			if frame.Response.IncompleteDetails != nil && frame.Response.IncompleteDetails.Reason == "max_output_tokens" {
				p.finish = "length"
			}
		}
		out.toolCalls = append(out.toolCalls, p.FlushPendingToolCalls()...)
		if p.finish == "" {
			if p.emittedTools {
				p.finish = "tool_calls"
			} else {
				p.finish = "stop"
			}
		}
		return out, true, false
	}
	return out, false, false
}
