package auth

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"strings"
)

const opaqueTokenBytes = 32

// GenerateOpaqueToken generates a 256-bit cryptographically random opaque token
// (raw URL-safe base64 without padding) along with its lowercase SHA-256 hex digest.
func GenerateOpaqueToken() (raw string, hashHex string, err error) {
	buf := make([]byte, opaqueTokenBytes)
	if _, err := rand.Read(buf); err != nil {
		return "", "", fmt.Errorf("auth: generate opaque token: %w", err)
	}
	raw = base64.RawURLEncoding.EncodeToString(buf)
	return raw, HashToken(raw), nil
}

// HashToken returns the lowercase SHA-256 hex digest of raw.
func HashToken(raw string) string {
	sum := sha256.Sum256([]byte(raw))
	return hex.EncodeToString(sum[:])
}

// ExtractBearerToken extracts a non-empty Bearer token from an Authorization header.
func ExtractBearerToken(headerValue string) (string, bool) {
	v := strings.TrimSpace(headerValue)
	if len(v) <= 7 || !strings.EqualFold(v[:7], "Bearer ") {
		return "", false
	}
	tok := strings.TrimSpace(v[7:])
	if tok == "" || strings.ContainsAny(tok, " \t\r\n") {
		return "", false
	}
	return tok, true
}
