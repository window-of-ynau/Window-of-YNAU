package kb

import (
	"cmp"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"slices"
	"strconv"
	"strings"
	"time"
)

const (
	// CanonicalDiffDomainV1 is Line 0 of the canonical diff payload signed by Ed25519.
	CanonicalDiffDomainV1 = "yunong-kb-diff-v1"
	// KEKSize is the required AES-256 key-encryption-key length in bytes.
	KEKSize = 32
	// DEKSize is the required per-pack data-encryption-key length in bytes.
	DEKSize = 32
)

var (
	ErrInvalidKEK        = errors.New("kb: KEK must be exactly 32 bytes")
	ErrInvalidDEK        = errors.New("kb: DEK must be exactly 32 bytes")
	ErrInvalidWrappedDEK = errors.New("kb: wrapped DEK is malformed or failed authentication")
	ErrInvalidSigningKey = errors.New("kb: invalid Ed25519 signing key")
)

// Entry represents a single versioned knowledge-pack item (or tombstone when Deleted is true).
type Entry struct {
	EntryID   string    `json:"entry_id"`
	Version   int64     `json:"version"`
	Category  string    `json:"category"`
	Title     string    `json:"title"`
	Content   string    `json:"content"`
	SourceRef string    `json:"source_ref"`
	Tags      string    `json:"tags"`
	Deleted   bool      `json:"deleted"`
	UpdatedAt time.Time `json:"updated_at,omitempty"`
}

// CanonicalDiffBytes produces the deterministic canonical byte representation of a
// KB pack diff that MUST match the Flutter client verifier byte-for-byte:
//
//  1. Sort a copy of entries ascending by (Version ASC, EntryID ASC).
//  2. Join lines with '\n':
//     - Line 0: "yunong-kb-diff-v1"
//     - Line 1: "<packID>|<fromVersion>|<latestVersion>|<keyVersion>|<len(entries)>"
//     - Subsequent lines: lowercase hex SHA-256 of:
//     entry_id + "\x00" + version + "\x00" + category + "\x00" + title + "\x00" +
//     content + "\x00" + source_ref + "\x00" + tags + "\x00" + deletedFlag ("1"|"0").
func CanonicalDiffBytes(packID string, fromVersion, latestVersion int64, keyVersion int, entries []Entry) []byte {
	sorted := make([]Entry, len(entries))
	copy(sorted, entries)
	slices.SortFunc(sorted, compareEntries)

	lines := make([]string, 0, 2+len(sorted))
	lines = append(lines,
		CanonicalDiffDomainV1,
		fmt.Sprintf("%s|%d|%d|%d|%d", packID, fromVersion, latestVersion, keyVersion, len(sorted)),
	)

	for _, e := range sorted {
		lines = append(lines, hashEntryCanonical(e))
	}

	return []byte(strings.Join(lines, "\n"))
}

func compareEntries(a, b Entry) int {
	if c := cmp.Compare(a.Version, b.Version); c != 0 {
		return c
	}
	return cmp.Compare(a.EntryID, b.EntryID)
}

func hashEntryCanonical(e Entry) string {
	deletedFlag := "0"
	if e.Deleted {
		deletedFlag = "1"
	}
	h := sha256.New()
	h.Write([]byte(e.EntryID))
	h.Write([]byte{0})
	h.Write([]byte(strconv.FormatInt(e.Version, 10)))
	h.Write([]byte{0})
	h.Write([]byte(e.Category))
	h.Write([]byte{0})
	h.Write([]byte(e.Title))
	h.Write([]byte{0})
	h.Write([]byte(e.Content))
	h.Write([]byte{0})
	h.Write([]byte(e.SourceRef))
	h.Write([]byte{0})
	h.Write([]byte(e.Tags))
	h.Write([]byte{0})
	h.Write([]byte(deletedFlag))
	return hex.EncodeToString(h.Sum(nil))
}

// SignDiff signs msg using priv and returns the standard base64 encoding of the
// 64-byte Ed25519 signature.
func SignDiff(priv ed25519.PrivateKey, msg []byte) string {
	sig := ed25519.Sign(priv, msg)
	return base64.StdEncoding.EncodeToString(sig)
}

// VerifyDiff verifies a standard base64 Ed25519 signature over msg using pub.
func VerifyDiff(pub ed25519.PublicKey, msg []byte, sigB64 string) bool {
	if len(pub) != ed25519.PublicKeySize {
		return false
	}
	sig, err := base64.StdEncoding.DecodeString(sigB64)
	if err != nil || len(sig) != ed25519.SignatureSize {
		return false
	}
	return ed25519.Verify(pub, msg, sig)
}

// GenerateSigningKeyPair generates a fresh Ed25519 key pair.
func GenerateSigningKeyPair() (ed25519.PublicKey, ed25519.PrivateKey, error) {
	return ed25519.GenerateKey(rand.Reader)
}

// ParseSigningKey accepts either a 32-byte Ed25519 seed or a 64-byte Ed25519 private key.
func ParseSigningKey(seedOrPriv []byte) (ed25519.PublicKey, ed25519.PrivateKey, error) {
	switch len(seedOrPriv) {
	case ed25519.SeedSize:
		priv := ed25519.NewKeyFromSeed(seedOrPriv)
		pub := priv.Public().(ed25519.PublicKey)
		return pub, priv, nil
	case ed25519.PrivateKeySize:
		priv := make(ed25519.PrivateKey, ed25519.PrivateKeySize)
		copy(priv, seedOrPriv)
		pub := priv.Public().(ed25519.PublicKey)
		return pub, priv, nil
	default:
		return nil, nil, ErrInvalidSigningKey
	}
}

// EncodePublicKey returns the standard base64 encoding of a 32-byte Ed25519 public key.
func EncodePublicKey(pub ed25519.PublicKey) string {
	return base64.StdEncoding.EncodeToString(pub)
}

// DecodePublicKey decodes a standard base64 Ed25519 public key.
func DecodePublicKey(b64 string) (ed25519.PublicKey, error) {
	raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(b64))
	if err != nil || len(raw) != ed25519.PublicKeySize {
		return nil, ErrInvalidSigningKey
	}
	return ed25519.PublicKey(raw), nil
}

// GenerateDEK generates a cryptographically random 32-byte data encryption key.
func GenerateDEK() ([]byte, error) {
	dek := make([]byte, DEKSize)
	if _, err := io.ReadFull(rand.Reader, dek); err != nil {
		return nil, fmt.Errorf("kb: generate DEK: %w", err)
	}
	return dek, nil
}

// WrapDEK encrypts a 32-byte DEK using a 32-byte KEK with AES-256-GCM.
// Output format: 12-byte random nonce || ciphertext || 16-byte GCM tag.
func WrapDEK(kek, dek []byte) ([]byte, error) {
	if len(kek) != KEKSize {
		return nil, ErrInvalidKEK
	}
	if len(dek) != DEKSize {
		return nil, ErrInvalidDEK
	}
	block, err := aes.NewCipher(kek)
	if err != nil {
		return nil, fmt.Errorf("kb: aes cipher: %w", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, fmt.Errorf("kb: aes-gcm: %w", err)
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := io.ReadFull(rand.Reader, nonce); err != nil {
		return nil, fmt.Errorf("kb: generate nonce: %w", err)
	}
	return gcm.Seal(nonce, nonce, dek, nil), nil
}

// UnwrapDEK decrypts a wrapped DEK produced by WrapDEK using a 32-byte KEK.
func UnwrapDEK(kek, wrapped []byte) ([]byte, error) {
	if len(kek) != KEKSize {
		return nil, ErrInvalidKEK
	}
	block, err := aes.NewCipher(kek)
	if err != nil {
		return nil, fmt.Errorf("kb: aes cipher: %w", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, fmt.Errorf("kb: aes-gcm: %w", err)
	}
	nonceSize := gcm.NonceSize()
	if len(wrapped) < nonceSize+gcm.Overhead() {
		return nil, ErrInvalidWrappedDEK
	}
	nonce := wrapped[:nonceSize]
	ciphertext := wrapped[nonceSize:]
	dek, err := gcm.Open(nil, nonce, ciphertext, nil)
	if err != nil {
		return nil, ErrInvalidWrappedDEK
	}
	if len(dek) != DEKSize {
		clear(dek)
		return nil, ErrInvalidWrappedDEK
	}
	return dek, nil
}
