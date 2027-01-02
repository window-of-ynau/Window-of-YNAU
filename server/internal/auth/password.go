package auth

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"errors"
	"fmt"
	"strconv"
	"strings"

	"golang.org/x/crypto/argon2"
)

const (
	minPasswordLen     = 8
	maxPasswordLen     = 128
	defaultMaxParallel = 4

	// Hard verification parameter caps to prevent DoS from corrupted/crafted PHC hashes.
	maxVerifyMemoryKiB = 256 * 1024 // 256 MiB
	maxVerifyTime      = 10
	maxVerifyThreads   = 8
	minSaltLen         = 8
	maxSaltLen         = 64
	minHashLen         = 16
	maxHashLen         = 64
)

// Argon2Params defines Argon2id cost parameters.
type Argon2Params struct {
	MemoryKiB   uint32
	Time        uint32
	Threads     uint8
	SaltLen     uint32
	KeyLen      uint32
	MaxParallel int
}

// DefaultArgon2Params returns OWASP-aligned Argon2id defaults bounded for cloud containers.
func DefaultArgon2Params() Argon2Params {
	return Argon2Params{
		MemoryKiB:   19 * 1024, // 19 MiB (OWASP minimum for t=2, p=1)
		Time:        2,
		Threads:     1,
		SaltLen:     16,
		KeyLen:      32,
		MaxParallel: defaultMaxParallel,
	}
}

// PasswordHasher hashes and verifies passwords with Argon2id guarded by a concurrency semaphore.
type PasswordHasher struct {
	params    Argon2Params
	sem       chan struct{}
	dummyHash string
}

// NewPasswordHasher creates a PasswordHasher and precomputes a dummy PHC hash for timing-safe login failures.
func NewPasswordHasher(params Argon2Params) (*PasswordHasher, error) {
	if params.MemoryKiB == 0 {
		params.MemoryKiB = 19 * 1024
	}
	if params.Time == 0 {
		params.Time = 2
	}
	if params.Threads == 0 {
		params.Threads = 1
	}
	if params.SaltLen < minSaltLen {
		params.SaltLen = 16
	}
	if params.KeyLen < minHashLen {
		params.KeyLen = 32
	}
	if params.MaxParallel < 1 {
		params.MaxParallel = defaultMaxParallel
	}
	h := &PasswordHasher{
		params: params,
		sem:    make(chan struct{}, params.MaxParallel),
	}
	dummy, err := h.Hash(context.Background(), "dummy-password-for-constant-timing!")
	if err != nil {
		return nil, fmt.Errorf("auth: init dummy hash: %w", err)
	}
	h.dummyHash = dummy
	return h, nil
}

// ValidatePassword checks baseline password length rules.
func ValidatePassword(password string) error {
	if len(password) < minPasswordLen || len(password) > maxPasswordLen {
		return ErrWeakPassword
	}
	return nil
}

func (h *PasswordHasher) acquire(ctx context.Context) error {
	select {
	case h.sem <- struct{}{}:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (h *PasswordHasher) release() {
	<-h.sem
}

// Hash derives an Argon2id PHC string ($argon2id$v=19$m=...,t=...,p=...$salt$hash).
func (h *PasswordHasher) Hash(ctx context.Context, password string) (string, error) {
	if err := h.acquire(ctx); err != nil {
		return "", err
	}
	defer h.release()

	salt := make([]byte, h.params.SaltLen)
	if _, err := rand.Read(salt); err != nil {
		return "", fmt.Errorf("auth: generate salt: %w", err)
	}
	sum := argon2.IDKey([]byte(password), salt, h.params.Time, h.params.MemoryKiB, h.params.Threads, h.params.KeyLen)

	b64Salt := base64.RawStdEncoding.EncodeToString(salt)
	b64Hash := base64.RawStdEncoding.EncodeToString(sum)
	return fmt.Sprintf("$argon2id$v=%d$m=%d,t=%d,p=%d$%s$%s",
		argon2.Version, h.params.MemoryKiB, h.params.Time, h.params.Threads, b64Salt, b64Hash), nil
}

// Verify checks a candidate password against an Argon2id PHC string in constant time.
func (h *PasswordHasher) Verify(ctx context.Context, password, encodedHash string) (bool, error) {
	mem, timeCost, threads, salt, expected, err := parsePHC(encodedHash)
	if err != nil {
		return false, err
	}
	if err := h.acquire(ctx); err != nil {
		return false, err
	}
	defer h.release()

	derived := argon2.IDKey([]byte(password), salt, timeCost, mem, threads, uint32(len(expected)))
	return subtle.ConstantTimeCompare(derived, expected) == 1, nil
}

// VerifyDummy executes a real Argon2id verification against the precomputed dummy hash
// so login attempts for unknown emails spend comparable CPU time.
func (h *PasswordHasher) VerifyDummy(ctx context.Context, password string) error {
	_, err := h.Verify(ctx, password, h.dummyHash)
	return err
}

func parsePHC(encoded string) (mem uint32, timeCost uint32, threads uint8, salt, hash []byte, err error) {
	parts := strings.Split(encoded, "$")
	if len(parts) != 6 || parts[0] != "" || parts[1] != "argon2id" {
		return 0, 0, 0, nil, nil, errors.New("auth: invalid argon2id PHC format")
	}
	if parts[2] != fmt.Sprintf("v=%d", argon2.Version) {
		return 0, 0, 0, nil, nil, errors.New("auth: unsupported argon2id version")
	}
	var gotM, gotT, gotP bool
	for _, kv := range strings.Split(parts[3], ",") {
		pair := strings.SplitN(kv, "=", 2)
		if len(pair) != 2 {
			return 0, 0, 0, nil, nil, errors.New("auth: malformed argon2id params")
		}
		val, convErr := strconv.ParseUint(pair[1], 10, 32)
		if convErr != nil {
			return 0, 0, 0, nil, nil, errors.New("auth: invalid argon2id numeric param")
		}
		switch pair[0] {
		case "m":
			mem = uint32(val)
			gotM = true
		case "t":
			timeCost = uint32(val)
			gotT = true
		case "p":
			if val > 255 {
				return 0, 0, 0, nil, nil, errors.New("auth: argon2id threads out of range")
			}
			threads = uint8(val)
			gotP = true
		default:
			return 0, 0, 0, nil, nil, errors.New("auth: unknown argon2id param")
		}
	}
	if !gotM || !gotT || !gotP ||
		mem == 0 || mem > maxVerifyMemoryKiB ||
		timeCost == 0 || timeCost > maxVerifyTime ||
		threads == 0 || threads > maxVerifyThreads {
		return 0, 0, 0, nil, nil, errors.New("auth: argon2id params out of bounds")
	}

	salt, err = base64.RawStdEncoding.DecodeString(parts[4])
	if err != nil || len(salt) < minSaltLen || len(salt) > maxSaltLen {
		return 0, 0, 0, nil, nil, errors.New("auth: invalid argon2id salt")
	}
	hash, err = base64.RawStdEncoding.DecodeString(parts[5])
	if err != nil || len(hash) < minHashLen || len(hash) > maxHashLen {
		return 0, 0, 0, nil, nil, errors.New("auth: invalid argon2id hash")
	}
	return mem, timeCost, threads, salt, hash, nil
}
