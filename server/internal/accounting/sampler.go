package accounting

import (
	"crypto/sha256"
	"encoding/binary"
)

// ShouldSample deterministically decides whether (userID, turnID) falls into
// the percent (0..100) sampling window using salted SHA-256 mod 100.
func ShouldSample(salt, userID, turnID string, percent int) bool {
	if percent <= 0 {
		return false
	}
	if percent >= 100 {
		return true
	}
	h := sha256.New()
	_, _ = h.Write([]byte(salt))
	_, _ = h.Write([]byte{0})
	_, _ = h.Write([]byte(userID))
	_, _ = h.Write([]byte{0})
	_, _ = h.Write([]byte(turnID))
	var sum [sha256.Size]byte
	h.Sum(sum[:0])

	bucket := binary.BigEndian.Uint64(sum[:8]) % 100
	return int(bucket) < percent
}
