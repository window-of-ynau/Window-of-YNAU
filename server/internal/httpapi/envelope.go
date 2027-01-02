package httpapi

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"time"
)

const (
	maxBodySmall        int64         = 64 << 10 // 64 KiB: auth, redeem, search, kb lease, admin invites/codes
	maxBodyChat         int64         = 2 << 20  // 2 MiB: /api/v1/chat/stream
	maxBodyAdminPublish int64         = 4 << 20  // 4 MiB: /internal/admin/packs/{id}/publish
	jsonBodyReadTimeout time.Duration = 15 * time.Second
)

// SuccessEnvelope is the unified Yunong JSON response envelope for 2xx responses.
type SuccessEnvelope struct {
	OK        bool   `json:"ok"`
	Data      any    `json:"data"`
	RequestID string `json:"request_id"`
}

// ErrorBody carries the machine-readable error code and sanitized user-facing message.
type ErrorBody struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

// ErrorEnvelope is the unified Yunong JSON response envelope for 4xx/5xx responses.
type ErrorEnvelope struct {
	OK        bool      `json:"ok"`
	Error     ErrorBody `json:"error"`
	RequestID string    `json:"request_id"`
}

// WriteJSON writes a unified success JSON envelope with status.
func WriteJSON(w http.ResponseWriter, status int, requestID string, data any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(SuccessEnvelope{
		OK:        true,
		Data:      data,
		RequestID: requestID,
	})
}

// WriteError writes a unified error JSON envelope with status.
func WriteError(w http.ResponseWriter, status int, requestID, code, message string) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(ErrorEnvelope{
		OK: false,
		Error: ErrorBody{
			Code:    code,
			Message: message,
		},
		RequestID: requestID,
	})
}

// DecodeJSON strictly decodes a single JSON object from r.Body with a hard byte cap,
// rejecting oversized payloads (413) and malformed or trailing garbage (400).
func DecodeJSON(w http.ResponseWriter, r *http.Request, maxBytes int64, dst any) (status int, code string, msg string, ok bool) {
	if r.Body == nil {
		return http.StatusBadRequest, "INVALID_JSON", "请求体不能为空", false
	}
	rc := http.NewResponseController(w)
	_ = rc.SetReadDeadline(time.Now().Add(jsonBodyReadTimeout))
	defer func() {
		_ = rc.SetReadDeadline(time.Time{})
	}()
	r.Body = http.MaxBytesReader(w, r.Body, maxBytes)
	dec := json.NewDecoder(r.Body)
	if err := dec.Decode(dst); err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			return http.StatusRequestEntityTooLarge, "PAYLOAD_TOO_LARGE", "请求体超过大小限制", false
		}
		if errors.Is(err, io.EOF) {
			return http.StatusBadRequest, "INVALID_JSON", "请求体不能为空", false
		}
		return http.StatusBadRequest, "INVALID_JSON", "请求 JSON 格式错误", false
	}
	// Reject any trailing non-whitespace tokens after the JSON payload.
	var trailing any
	if err := dec.Decode(&trailing); !errors.Is(err, io.EOF) {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			return http.StatusRequestEntityTooLarge, "PAYLOAD_TOO_LARGE", "请求体超过大小限制", false
		}
		return http.StatusBadRequest, "INVALID_JSON", "请求体包含多余内容", false
	}
	return 0, "", "", true
}
