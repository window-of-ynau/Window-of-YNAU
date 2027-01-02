package accounting

import "unicode"

// ToolFunctionForEstimate mirrors the function payload inside a tool call.
type ToolFunctionForEstimate struct {
	Name      string `json:"name"`
	Arguments string `json:"arguments"`
}

// ToolCallForEstimate mirrors an assistant tool_calls[] entry.
type ToolCallForEstimate struct {
	ID       string                  `json:"id"`
	Type     string                  `json:"type,omitempty"`
	Function ToolFunctionForEstimate `json:"function"`
}

// MessageForEstimate mirrors a chat message including tool metadata fields.
type MessageForEstimate struct {
	Role       string                `json:"role"`
	Content    string                `json:"content"`
	Name       string                `json:"name,omitempty"`
	ToolCallID string                `json:"tool_call_id,omitempty"`
	ToolCalls  []ToolCallForEstimate `json:"tool_calls,omitempty"`
}

// EstimateTextTokens estimates token count conservatively across ASCII, CJK, and emoji runes
// so CJK prompts cannot bypass MAX_INPUT_TOKENS limits.
func EstimateTextTokens(s string) int {
	if s == "" {
		return 0
	}
	// Accumulate in quarter-tokens (1 ASCII char = 1/4 token, 1 CJK rune = 1.5 tokens,
	// supplementary plane / emoji = 2 tokens, other non-ASCII = 1 token).
	quarters := 0
	for _, r := range s {
		switch {
		case r < 0x80:
			quarters += 1
		case isWideOrCJKRune(r):
			quarters += 6
		case r > 0xFFFF:
			quarters += 8
		default:
			quarters += 4
		}
	}
	tokens := (quarters + 3) / 4
	if tokens < 1 {
		return 1
	}
	return tokens
}

// EstimateMessagesTokens estimates total input tokens across all messages, including
// role, content, name, tool_call_id, and tool_calls[].{id,type,function.{name,arguments}}
// (closes audit P1 MAX_INPUT_TOKENS bypass via uncounted tool metadata and CJK undercounting).
func EstimateMessagesTokens(messages []MessageForEstimate) int {
	if len(messages) == 0 {
		return 0
	}
	total := 3 // assistant reply priming overhead
	for _, m := range messages {
		total += 4 // per-message framing overhead
		total += EstimateTextTokens(m.Role)
		total += EstimateTextTokens(m.Content)
		total += EstimateTextTokens(m.Name)
		total += EstimateTextTokens(m.ToolCallID)
		for _, tc := range m.ToolCalls {
			total += 4 // per tool-call framing overhead
			total += EstimateTextTokens(tc.ID)
			total += EstimateTextTokens(tc.Type)
			total += EstimateTextTokens(tc.Function.Name)
			total += EstimateTextTokens(tc.Function.Arguments)
		}
	}
	return total
}

func isWideOrCJKRune(r rune) bool {
	if unicode.In(r, unicode.Han, unicode.Hiragana, unicode.Katakana, unicode.Hangul) {
		return true
	}
	// CJK symbols/punctuation and fullwidth forms.
	return (r >= 0x3000 && r <= 0x303F) || (r >= 0xFF00 && r <= 0xFFEF)
}
