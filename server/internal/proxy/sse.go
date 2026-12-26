package proxy

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
)

const (
	// MaxSSELineBytes bounds any single incoming SSE line to prevent OOM.
	MaxSSELineBytes = 256 << 10 // 256 KiB
	// MaxSSEEventBytes bounds the accumulated data payload of a single SSE event.
	MaxSSEEventBytes = 1 << 20 // 1 MiB
)

var (
	// ErrSSELineTooLong is returned when a single upstream SSE line exceeds MaxLineBytes.
	ErrSSELineTooLong = errors.New("sse: line exceeds maximum length")
	// ErrSSEEventTooLarge is returned when an upstream SSE event exceeds MaxEventBytes.
	ErrSSEEventTooLarge = errors.New("sse: event exceeds maximum size")
)

// SSEEvent represents a parsed Server-Sent Events frame.
type SSEEvent struct {
	Event string
	Data  string
	ID    string
}

// IsDone reports whether this frame is the standard OpenAI/SSE "[DONE]" sentinel.
func (e SSEEvent) IsDone() bool {
	return strings.TrimSpace(e.Data) == "[DONE]"
}

// SSEReader reads SSE frames from an io.Reader with strict line and event size bounds.
// It handles \r\n, \n, multi-line data: fields, comments (: ...), and [DONE].
type SSEReader struct {
	br            *bufio.Reader
	maxLineBytes  int
	maxEventBytes int
	eof           bool
}

// NewSSEReader creates a bounded SSEReader with default limits (256 KiB line, 1 MiB event).
func NewSSEReader(r io.Reader) *SSEReader {
	return NewSSEReaderWithLimits(r, MaxSSELineBytes, MaxSSEEventBytes)
}

// NewSSEReaderWithLimits creates an SSEReader with custom line and event bounds.
func NewSSEReaderWithLimits(r io.Reader, maxLineBytes, maxEventBytes int) *SSEReader {
	if maxLineBytes <= 0 {
		maxLineBytes = MaxSSELineBytes
	}
	if maxEventBytes <= 0 {
		maxEventBytes = MaxSSEEventBytes
	}
	bufSize := 16 << 10
	if maxLineBytes < bufSize {
		bufSize = maxLineBytes
	}
	return &SSEReader{
		br:            bufio.NewReaderSize(r, bufSize),
		maxLineBytes:  maxLineBytes,
		maxEventBytes: maxEventBytes,
	}
}

// Next reads and returns the next complete SSEEvent, or io.EOF when the stream ends.
func (r *SSEReader) Next() (SSEEvent, error) {
	if r.eof {
		return SSEEvent{}, io.EOF
	}

	var (
		eventName string
		eventID   string
		dataLines []string
		dataBytes int
		hasData   bool
	)

	for {
		line, isEOF, err := r.readLineBounded()
		if err != nil {
			return SSEEvent{}, err
		}

		if line == "" {
			if hasData {
				if isEOF {
					r.eof = true
				}
				return SSEEvent{
					Event: eventName,
					Data:  strings.Join(dataLines, "\n"),
					ID:    eventID,
				}, nil
			}
			// Reset event metadata on blank line even if no data lines were seen.
			eventName = ""
			eventID = ""
			if isEOF {
				r.eof = true
				return SSEEvent{}, io.EOF
			}
			continue
		}

		// Comments start with ':' and are ignored per SSE spec.
		if line[0] != ':' {
			field, value, found := strings.Cut(line, ":")
			if found && strings.HasPrefix(value, " ") {
				value = value[1:]
			}
			switch field {
			case "event":
				eventName = value
			case "data":
				addLen := len(value)
				if hasData {
					addLen++ // account for joining '\n'
				}
				if dataBytes+addLen > r.maxEventBytes {
					return SSEEvent{}, ErrSSEEventTooLarge
				}
				dataBytes += addLen
				dataLines = append(dataLines, value)
				hasData = true
			case "id":
				if !strings.ContainsRune(value, '\x00') {
					eventID = value
				}
			}
		}

		if isEOF {
			r.eof = true
			if hasData {
				return SSEEvent{
					Event: eventName,
					Data:  strings.Join(dataLines, "\n"),
					ID:    eventID,
				}, nil
			}
			return SSEEvent{}, io.EOF
		}
	}
}

// readLineBounded reads a single line terminated by \n or \r\n without ever
// buffering more than maxLineBytes in memory.
func (r *SSEReader) readLineBounded() (string, bool, error) {
	var buf bytes.Buffer
	for {
		frag, err := r.br.ReadSlice('\n')
		if err == nil {
			// Strip trailing \n (and optional preceding \r).
			lineBytes := trimLineEnding(frag)
			if buf.Len() == 0 {
				if len(lineBytes) > r.maxLineBytes {
					return "", false, ErrSSELineTooLong
				}
				return string(lineBytes), false, nil
			}
			if buf.Len()+len(lineBytes) > r.maxLineBytes {
				return "", false, ErrSSELineTooLong
			}
			buf.Write(lineBytes)
			return string(trimTrailingCR(buf.Bytes())), false, nil
		}

		if errors.Is(err, bufio.ErrBufferFull) {
			if buf.Len()+len(frag) > r.maxLineBytes {
				return "", false, ErrSSELineTooLong
			}
			buf.Write(frag)
			continue
		}

		if errors.Is(err, io.EOF) {
			if buf.Len()+len(frag) > r.maxLineBytes {
				return "", true, ErrSSELineTooLong
			}
			if buf.Len() == 0 {
				return string(trimLineEnding(frag)), true, nil
			}
			buf.Write(frag)
			return string(trimLineEnding(buf.Bytes())), true, nil
		}

		return "", false, err
	}
}

func trimLineEnding(b []byte) []byte {
	if len(b) > 0 && b[len(b)-1] == '\n' {
		b = b[:len(b)-1]
	}
	return trimTrailingCR(b)
}

func trimTrailingCR(b []byte) []byte {
	if len(b) > 0 && b[len(b)-1] == '\r' {
		b = b[:len(b)-1]
	}
	return b
}

// SSEWriter writes formatted Yunong SSE events and keepalive comments with immediate flushing.
type SSEWriter struct {
	w       io.Writer
	flusher http.Flusher
}

// NewSSEWriter wraps an http.ResponseWriter as an SSEWriter.
func NewSSEWriter(w http.ResponseWriter) *SSEWriter {
	flusher, _ := w.(http.Flusher)
	return &SSEWriter{w: w, flusher: flusher}
}

// NewSSEWriterWithFlusher wraps an arbitrary io.Writer and optional http.Flusher.
func NewSSEWriterWithFlusher(w io.Writer, flusher http.Flusher) *SSEWriter {
	return &SSEWriter{w: w, flusher: flusher}
}

// WriteSSEHeaders sets standard non-buffered SSE response headers and HTTP 200 status.
func WriteSSEHeaders(w http.ResponseWriter) {
	h := w.Header()
	h.Set("Content-Type", "text/event-stream; charset=utf-8")
	h.Set("Cache-Control", "no-cache, no-transform")
	h.Set("Connection", "keep-alive")
	h.Set("X-Accel-Buffering", "no")
	w.WriteHeader(http.StatusOK)
	if flusher, ok := w.(http.Flusher); ok {
		flusher.Flush()
	}
}

// WriteEvent writes `event: <name>\ndata: <json>\n\n` and flushes immediately.
func (s *SSEWriter) WriteEvent(name string, payload any) error {
	raw, err := json.Marshal(payload)
	if err != nil {
		return fmt.Errorf("sse: marshal event %q: %w", name, err)
	}
	if _, err := fmt.Fprintf(s.w, "event: %s\ndata: %s\n\n", name, raw); err != nil {
		return err
	}
	if s.flusher != nil {
		s.flusher.Flush()
	}
	return nil
}

// WriteKeepalive writes an SSE comment heartbeat `: keepalive\n\n` and flushes.
func (s *SSEWriter) WriteKeepalive() error {
	if _, err := io.WriteString(s.w, ": keepalive\n\n"); err != nil {
		return err
	}
	if s.flusher != nil {
		s.flusher.Flush()
	}
	return nil
}
