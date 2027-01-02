package proxy

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"
)

// geminiGenerateCodec implements ChatProtocolCodec for Google Gemini
// streamGenerateContent SSE streaming.
type geminiGenerateCodec struct{}

func (geminiGenerateCodec) Protocol() string   { return ProtocolGeminiGenerate }
func (geminiGenerateCodec) Kind() UpstreamKind { return UpstreamGeminiGenerate }

func (geminiGenerateCodec) ResolveEndpoint(baseURL, model string) (string, error) {
	u, err := parseHTTPBaseURL(baseURL)
	if err != nil {
		return "", err
	}

	if !strings.Contains(u.Path, ":streamGenerateContent") {
		rawModel := strings.TrimSpace(model)
		if rawModel == "" {
			return "", errors.New("gemini: model is required to build streamGenerateContent URL")
		}
		escapedModel := url.PathEscape(rawModel)
		trimmedPath := strings.TrimRight(u.Path, "/")
		prefix := trimmedPath
		if !strings.HasSuffix(trimmedPath, "/v1beta") && !strings.HasSuffix(trimmedPath, "/v1") {
			prefix = trimmedPath + "/v1beta"
		}
		u.Path = prefix + "/models/" + rawModel + ":streamGenerateContent"
		if escapedModel != rawModel {
			u.RawPath = prefix + "/models/" + escapedModel + ":streamGenerateContent"
		}
	}

	q := u.Query()
	q.Set("alt", "sse")
	u.RawQuery = q.Encode()
	return u.String(), nil
}

func (geminiGenerateCodec) ApplyHeaders(req *http.Request, target UpstreamTarget) {
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "text/event-stream")
	if target.APIKey != "" {
		if target.AuthHeader != "" {
			req.Header.Set(target.AuthHeader, target.APIKey)
		} else {
			req.Header.Set("x-goog-api-key", target.APIKey)
		}
	}
	applyExtraHeaders(req, target.ExtraHeaders)
}

func (geminiGenerateCodec) BuildBody(req ChatRequest, _ string) ([]byte, error) {
	var systemTexts []string
	if len(req.System) > 0 && strings.TrimSpace(string(req.System)) != "null" {
		systemTexts = append(systemTexts, extractMessageTexts(req.System)...)
	}

	type geminiContent struct {
		Role  string           `json:"role"`
		Parts []map[string]any `json:"parts"`
	}

	contents := make([]geminiContent, 0, len(req.Messages))
	toolIDToName := make(map[string]string)
	lastWasToolResponse := false

	for _, rawMsg := range req.Messages {
		var msg struct {
			Role       string          `json:"role"`
			Content    json.RawMessage `json:"content"`
			Name       string          `json:"name"`
			ToolCallID string          `json:"tool_call_id"`
			ToolCalls  []struct {
				ID       string `json:"id"`
				Type     string `json:"type"`
				Function struct {
					Name      string          `json:"name"`
					Arguments json.RawMessage `json:"arguments"`
				} `json:"function"`
			} `json:"tool_calls"`
		}
		if err := json.Unmarshal(rawMsg, &msg); err != nil {
			return nil, fmt.Errorf("gemini: decode message: %w", err)
		}

		role := strings.ToLower(strings.TrimSpace(msg.Role))
		switch role {
		case "system":
			systemTexts = append(systemTexts, extractMessageTexts(msg.Content)...)

		case "user":
			parts := textPartsFromRaw(msg.Content)
			if len(parts) > 0 {
				contents = append(contents, geminiContent{Role: "user", Parts: parts})
				lastWasToolResponse = false
			}

		case "assistant", "model":
			parts := textPartsFromRaw(msg.Content)
			for _, tc := range msg.ToolCalls {
				fnName := strings.TrimSpace(tc.Function.Name)
				if fnName == "" {
					continue
				}
				if tc.ID != "" {
					toolIDToName[tc.ID] = fnName
				}
				argsObj := parseToolArgsObject(tc.Function.Arguments)
				parts = append(parts, map[string]any{
					"functionCall": map[string]any{
						"name": fnName,
						"args": argsObj,
					},
				})
			}
			if len(parts) > 0 {
				contents = append(contents, geminiContent{Role: "model", Parts: parts})
				lastWasToolResponse = false
			}

		case "tool":
			fnName := strings.TrimSpace(msg.Name)
			if fnName == "" && msg.ToolCallID != "" {
				fnName = toolIDToName[msg.ToolCallID]
			}
			if fnName == "" {
				fnName = strings.TrimSpace(msg.ToolCallID)
			}
			if fnName == "" {
				fnName = "tool"
			}
			respObj := parseToolResponseObject(msg.Content)
			part := map[string]any{
				"functionResponse": map[string]any{
					"name":     fnName,
					"response": respObj,
				},
			}
			if lastWasToolResponse && len(contents) > 0 && contents[len(contents)-1].Role == "user" {
				contents[len(contents)-1].Parts = append(contents[len(contents)-1].Parts, part)
			} else {
				contents = append(contents, geminiContent{Role: "user", Parts: []map[string]any{part}})
				lastWasToolResponse = true
			}

		default:
			parts := textPartsFromRaw(msg.Content)
			if len(parts) > 0 {
				contents = append(contents, geminiContent{Role: "user", Parts: parts})
				lastWasToolResponse = false
			}
		}
	}

	payload := map[string]any{
		"contents": contents,
	}

	if len(systemTexts) > 0 {
		payload["systemInstruction"] = map[string]any{
			"parts": []map[string]any{
				{"text": strings.Join(systemTexts, "\n\n")},
			},
		}
	}

	if len(req.Tools) > 0 {
		if decls := convertToolsToGeminiDeclarations(req.Tools); len(decls) > 0 {
			payload["tools"] = []map[string]any{
				{"functionDeclarations": decls},
			}
		}
	}

	genCfg := make(map[string]any)
	if req.Temperature != nil {
		genCfg["temperature"] = *req.Temperature
	}
	if req.MaxOutputTokens > 0 {
		genCfg["maxOutputTokens"] = req.MaxOutputTokens
	}
	if len(genCfg) > 0 {
		payload["generationConfig"] = genCfg
	}

	return json.Marshal(payload)
}

func (geminiGenerateCodec) NewStreamParser() StreamParser {
	return &geminiStreamParser{streamParserBase: newStreamParserBase()}
}

type geminiStreamParser struct {
	streamParserBase
	nextToolIdx int
}

func (p *geminiStreamParser) Feed(ev SSEEvent) (out translatedChunk, done bool, isError bool) {
	data, skip, isErr := checkSSEErrorFrame(ev)
	if isErr {
		return out, false, true
	}
	if skip {
		return out, false, false
	}

	var chunk struct {
		Candidates []struct {
			Content struct {
				Parts []struct {
					Text         string `json:"text"`
					FunctionCall *struct {
						ID   string          `json:"id,omitempty"`
						Name string          `json:"name"`
						Args json.RawMessage `json:"args"`
					} `json:"functionCall"`
				} `json:"parts"`
			} `json:"content"`
			FinishReason string `json:"finishReason"`
		} `json:"candidates"`
		UsageMetadata *struct {
			PromptTokenCount     int `json:"promptTokenCount"`
			CandidatesTokenCount int `json:"candidatesTokenCount"`
		} `json:"usageMetadata"`
	}
	if err := json.Unmarshal([]byte(data), &chunk); err != nil {
		return out, false, false
	}

	if chunk.UsageMetadata != nil {
		p.mergeUsage(chunk.UsageMetadata.PromptTokenCount, chunk.UsageMetadata.CandidatesTokenCount)
	}

	if len(chunk.Candidates) > 0 {
		cand := chunk.Candidates[0]
		for _, part := range cand.Content.Parts {
			if part.Text != "" {
				out.deltas = append(out.deltas, part.Text)
			}
			if part.FunctionCall != nil && strings.TrimSpace(part.FunctionCall.Name) != "" {
				idx := p.nextToolIdx
				p.nextToolIdx++
				callID := strings.TrimSpace(part.FunctionCall.ID)
				if callID == "" {
					callID = fmt.Sprintf("call_gemini_%d", idx)
				}
				args := json.RawMessage(`{}`)
				if trimmedArgs := strings.TrimSpace(string(part.FunctionCall.Args)); trimmedArgs != "" && trimmedArgs != "null" && json.Valid([]byte(trimmedArgs)) {
					args = json.RawMessage(trimmedArgs)
				}
				p.emittedTools = true
				out.toolCalls = append(out.toolCalls, sseToolCallPayload{
					ID:        callID,
					Name:      part.FunctionCall.Name,
					Arguments: args,
					Index:     &idx,
				})
			}
		}

		if cand.FinishReason != "" {
			switch strings.ToUpper(strings.TrimSpace(cand.FinishReason)) {
			case "MAX_TOKENS":
				p.finish = "length"
			case "STOP":
				if p.emittedTools {
					p.finish = "tool_calls"
				} else {
					p.finish = "stop"
				}
			default:
				p.finish = normalizeFinishReason(cand.FinishReason)
			}
		}
	}

	return out, false, false
}

func extractMessageTexts(raw json.RawMessage) []string {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return nil
	}
	var s string
	if err := json.Unmarshal(raw, &s); err == nil {
		if s != "" {
			return []string{s}
		}
		return nil
	}
	// Array of content blocks (OpenAI/Anthropic multi-part format).
	var blocks []struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if err := json.Unmarshal(raw, &blocks); err == nil {
		var out []string
		for _, b := range blocks {
			if b.Text != "" {
				out = append(out, b.Text)
			}
		}
		return out
	}
	// Gemini-shaped object {"parts": [{"text": "..."}]}.
	var geminiObj struct {
		Parts []struct {
			Text string `json:"text"`
		} `json:"parts"`
	}
	if err := json.Unmarshal(raw, &geminiObj); err == nil && len(geminiObj.Parts) > 0 {
		var out []string
		for _, pt := range geminiObj.Parts {
			if pt.Text != "" {
				out = append(out, pt.Text)
			}
		}
		return out
	}
	return nil
}

func textPartsFromRaw(raw json.RawMessage) []map[string]any {
	texts := extractMessageTexts(raw)
	if len(texts) == 0 {
		return nil
	}
	parts := make([]map[string]any, 0, len(texts))
	for _, t := range texts {
		parts = append(parts, map[string]any{"text": t})
	}
	return parts
}

func parseToolArgsObject(raw json.RawMessage) map[string]any {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return map[string]any{}
	}
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err == nil && obj != nil {
		return obj
	}
	// OpenAI encodes function.arguments as a JSON string.
	var asStr string
	if err := json.Unmarshal(raw, &asStr); err == nil {
		if strings.TrimSpace(asStr) == "" {
			return map[string]any{}
		}
		if err := json.Unmarshal([]byte(asStr), &obj); err == nil && obj != nil {
			return obj
		}
		return map[string]any{"raw": asStr}
	}
	return map[string]any{}
}

func parseToolResponseObject(raw json.RawMessage) map[string]any {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return map[string]any{"result": ""}
	}
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err == nil && obj != nil {
		return obj
	}
	var asStr string
	if err := json.Unmarshal(raw, &asStr); err == nil {
		var nested map[string]any
		if err := json.Unmarshal([]byte(asStr), &nested); err == nil && nested != nil {
			return nested
		}
		return map[string]any{"result": asStr}
	}
	return map[string]any{"result": trimmed}
}

func convertToolsToGeminiDeclarations(rawTools []json.RawMessage) []map[string]any {
	decls := make([]map[string]any, 0, len(rawTools))
	for _, raw := range rawTools {
		// Case 1: Already wrapped as {"functionDeclarations": [...]}.
		var wrapped struct {
			FunctionDeclarations []map[string]any `json:"functionDeclarations"`
		}
		if err := json.Unmarshal(raw, &wrapped); err == nil && len(wrapped.FunctionDeclarations) > 0 {
			decls = append(decls, wrapped.FunctionDeclarations...)
			continue
		}

		// Case 2: OpenAI tool format {"type":"function","function":{name, description, parameters}}.
		var oai struct {
			Type     string `json:"type"`
			Function *struct {
				Name        string          `json:"name"`
				Description string          `json:"description,omitempty"`
				Parameters  json.RawMessage `json:"parameters,omitempty"`
			} `json:"function"`
			// Case 3: Bare declaration / Anthropic tool format {name, description, parameters|input_schema}.
			Name        string          `json:"name"`
			Description string          `json:"description,omitempty"`
			Parameters  json.RawMessage `json:"parameters,omitempty"`
			InputSchema json.RawMessage `json:"input_schema,omitempty"`
		}
		if err := json.Unmarshal(raw, &oai); err != nil {
			continue
		}
		if oai.Function != nil && strings.TrimSpace(oai.Function.Name) != "" {
			decl := map[string]any{"name": oai.Function.Name}
			if oai.Function.Description != "" {
				decl["description"] = oai.Function.Description
			}
			if len(oai.Function.Parameters) > 0 && string(oai.Function.Parameters) != "null" {
				decl["parameters"] = oai.Function.Parameters
			}
			decls = append(decls, decl)
			continue
		}
		if strings.TrimSpace(oai.Name) != "" {
			decl := map[string]any{"name": oai.Name}
			if oai.Description != "" {
				decl["description"] = oai.Description
			}
			params := oai.Parameters
			if len(params) == 0 || string(params) == "null" {
				params = oai.InputSchema
			}
			if len(params) > 0 && string(params) != "null" {
				decl["parameters"] = params
			}
			decls = append(decls, decl)
		}
	}
	return decls
}
