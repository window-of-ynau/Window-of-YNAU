package kb

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"
)

const (
	MinLeaseTTL     = 24 * time.Hour
	MaxLeaseTTL     = 72 * time.Hour
	DefaultLeaseTTL = 48 * time.Hour

	maxPackIDLen = 64
)

var (
	// ErrEntitlementExpired is returned when the caller lacks an active paid entitlement.
	ErrEntitlementExpired = errors.New("kb: active entitlement required")
	// ErrPackNotFound is returned when the requested pack_id does not exist.
	ErrPackNotFound = errors.New("kb: pack not found")
	// ErrPackInactive is returned when the requested pack has been deactivated.
	ErrPackInactive = errors.New("kb: pack is inactive")
	// ErrInvalidInput is returned when publish or query parameters are invalid.
	ErrInvalidInput = errors.New("kb: invalid input")
)

// PackRecord mirrors the `kb_packs` database table.
// DEKWrapped is intentionally tagged `json:"-"` so it can never be serialized into public API responses.
type PackRecord struct {
	PackID         string    `json:"pack_id"`
	Name           string    `json:"name"`
	Description    string    `json:"description"`
	SchoolScope    string    `json:"school_scope"`
	CurrentVersion int64     `json:"current_version"`
	KeyVersion     int       `json:"key_version"`
	DEKWrapped     []byte    `json:"-"`
	SigningPubKey  string    `json:"signing_pubkey"`
	Active         bool      `json:"active"`
	CreatedAt      time.Time `json:"created_at"`
	UpdatedAt      time.Time `json:"updated_at"`
}

// PackSummary is the public catalog representation returned by ListPacks (NO DEK!).
type PackSummary struct {
	PackID         string    `json:"pack_id"`
	Name           string    `json:"name"`
	Description    string    `json:"description"`
	SchoolScope    string    `json:"school_scope"`
	CurrentVersion int64     `json:"current_version"`
	KeyVersion     int       `json:"key_version"`
	SigningPubKey  string    `json:"signing_pubkey"`
	UpdatedAt      time.Time `json:"updated_at"`
}

// DiffResponse is returned by GetDiff with an Ed25519 signature over CanonicalDiffBytes.
type DiffResponse struct {
	PackID        string  `json:"pack_id"`
	FromVersion   int64   `json:"from_version"`
	LatestVersion int64   `json:"latest_version"`
	KeyVersion    int     `json:"key_version"`
	SigningPubKey string  `json:"signing_pubkey"`
	Signature     string  `json:"signature"`
	Entries       []Entry `json:"entries"`
}

// LeaseResponse carries a time-bounded (24..72h) unwrapped DEK for an entitled user.
type LeaseResponse struct {
	PackID         string    `json:"pack_id"`
	KeyVersion     int       `json:"key_version"`
	DEKB64         string    `json:"dek_b64"`
	LeaseExpiresAt time.Time `json:"lease_expires_at"`
	TTLHours       int       `json:"ttl_hours"`
}

// PublishEntryInput describes an entry to upsert (or tombstone via Deleted: true) during PublishEntries.
type PublishEntryInput struct {
	EntryID   string `json:"entry_id"`
	Category  string `json:"category"`
	Title     string `json:"title"`
	Content   string `json:"content"`
	SourceRef string `json:"source_ref"`
	Tags      string `json:"tags"`
	Deleted   bool   `json:"deleted"`
}

// PublishResult summarizes a completed knowledge pack publish operation.
type PublishResult struct {
	PackID        string `json:"pack_id"`
	Version       int64  `json:"version"`
	KeyVersion    int    `json:"key_version"`
	EntriesCount  int    `json:"entries_count"`
	SigningPubKey string `json:"signing_pubkey"`
}

// Repository abstracts PostgreSQL persistence for `kb_packs`, `kb_pack_entries`, and `kb_leases`.
type Repository interface {
	ListActivePacks(ctx context.Context) ([]PackRecord, error)
	GetPack(ctx context.Context, packID string) (*PackRecord, error)
	UpsertPack(ctx context.Context, pack PackRecord) error
	UpsertEntries(ctx context.Context, packID string, entries []Entry) error
	GetDiffEntries(ctx context.Context, packID string, sinceVersion int64) ([]Entry, error)
	RecordLease(ctx context.Context, userID, packID string, keyVersion int, expiresAt time.Time) error
}

// EntitlementChecker verifies whether a user holds an active paid subscription/entitlement.
type EntitlementChecker interface {
	HasActiveEntitlement(ctx context.Context, userID string) (bool, error)
}

// Config configures the encrypted KB Service.
type Config struct {
	KEK        []byte             // 32-byte AES-256 master key
	SigningKey ed25519.PrivateKey // 64-byte Ed25519 private key
	LeaseTTL   time.Duration      // clamped to [24h, 72h], default 48h
	Now        func() time.Time   // optional clock hook for deterministic tests
}

// Service manages commercial encrypted KB catalogs, Ed25519-signed incremental diffs,
// and 24~72h DEK leases.
type Service struct {
	repo             Repository
	entitlements     EntitlementChecker
	kek              []byte
	signingKey       ed25519.PrivateKey
	signingPubKeyB64 string
	leaseTTL         time.Duration
	now              func() time.Time
}

// NewService validates cryptographic keys and returns a ready-to-use KB Service.
func NewService(repo Repository, entitlements EntitlementChecker, cfg Config) (*Service, error) {
	if repo == nil {
		return nil, fmt.Errorf("%w: repository is required", ErrInvalidInput)
	}
	if len(cfg.KEK) != KEKSize {
		return nil, ErrInvalidKEK
	}
	pub, priv, err := ParseSigningKey(cfg.SigningKey)
	if err != nil {
		return nil, err
	}

	kekCopy := make([]byte, KEKSize)
	copy(kekCopy, cfg.KEK)

	ttl := clampLeaseTTL(cfg.LeaseTTL)
	clock := cfg.Now
	if clock == nil {
		clock = func() time.Time { return time.Now().UTC() }
	}

	return &Service{
		repo:             repo,
		entitlements:     entitlements,
		kek:              kekCopy,
		signingKey:       priv,
		signingPubKeyB64: EncodePublicKey(pub),
		leaseTTL:         ttl,
		now:              clock,
	}, nil
}

// SigningPublicKey returns the base64-encoded Ed25519 public key used to sign diffs.
func (s *Service) SigningPublicKey() string {
	return s.signingPubKeyB64
}

// LeaseTTL returns the clamped DEK lease TTL duration.
func (s *Service) LeaseTTL() time.Duration {
	return s.leaseTTL
}

// ListPacks returns active KB pack catalog metadata without exposing any DEK material.
func (s *Service) ListPacks(ctx context.Context) ([]PackSummary, error) {
	packs, err := s.repo.ListActivePacks(ctx)
	if err != nil {
		return nil, err
	}
	summaries := make([]PackSummary, 0, len(packs))
	for _, p := range packs {
		if !p.Active {
			continue
		}
		pubKey := p.SigningPubKey
		if pubKey == "" {
			pubKey = s.signingPubKeyB64
		}
		summaries = append(summaries, PackSummary{
			PackID:         p.PackID,
			Name:           p.Name,
			Description:    p.Description,
			SchoolScope:    p.SchoolScope,
			CurrentVersion: p.CurrentVersion,
			KeyVersion:     p.KeyVersion,
			SigningPubKey:  pubKey,
			UpdatedAt:      p.UpdatedAt,
		})
	}
	return summaries, nil
}

// GetDiff verifies the caller's active entitlement, fetches all entries with
// version > sinceVersion, and returns an Ed25519-signed DiffResponse.
func (s *Service) GetDiff(ctx context.Context, userID, packID string, sinceVersion int64) (*DiffResponse, error) {
	if err := s.requireEntitlement(ctx, userID); err != nil {
		return nil, err
	}
	if !isValidPackID(packID) {
		return nil, fmt.Errorf("%w: invalid pack_id", ErrInvalidInput)
	}
	if sinceVersion < 0 {
		sinceVersion = 0
	}

	pack, err := s.repo.GetPack(ctx, packID)
	if err != nil {
		return nil, err
	}
	if pack == nil {
		return nil, ErrPackNotFound
	}
	if !pack.Active {
		return nil, ErrPackInactive
	}

	entries, err := s.repo.GetDiffEntries(ctx, pack.PackID, sinceVersion)
	if err != nil {
		return nil, err
	}
	if entries == nil {
		entries = make([]Entry, 0)
	} else {
		// Ensure deterministic ordering matching CanonicalDiffBytes.
		entries = append([]Entry(nil), entries...)
		slices.SortFunc(entries, compareEntries)
	}

	canonical := CanonicalDiffBytes(pack.PackID, sinceVersion, pack.CurrentVersion, pack.KeyVersion, entries)
	signature := SignDiff(s.signingKey, canonical)

	return &DiffResponse{
		PackID:        pack.PackID,
		FromVersion:   sinceVersion,
		LatestVersion: pack.CurrentVersion,
		KeyVersion:    pack.KeyVersion,
		SigningPubKey: s.signingPubKeyB64,
		Signature:     signature,
		Entries:       entries,
	}, nil
}

// IssueLease verifies the caller's active entitlement, unwraps the pack's DEK
// with the server KEK, records a lease audit row, and returns a time-bounded LeaseResponse.
func (s *Service) IssueLease(ctx context.Context, userID, packID string) (*LeaseResponse, error) {
	if err := s.requireEntitlement(ctx, userID); err != nil {
		return nil, err
	}
	if !isValidPackID(packID) {
		return nil, fmt.Errorf("%w: invalid pack_id", ErrInvalidInput)
	}

	pack, err := s.repo.GetPack(ctx, packID)
	if err != nil {
		return nil, err
	}
	if pack == nil {
		return nil, ErrPackNotFound
	}
	if !pack.Active {
		return nil, ErrPackInactive
	}

	dek, err := UnwrapDEK(s.kek, pack.DEKWrapped)
	if err != nil {
		return nil, err
	}
	defer clear(dek)

	expiresAt := s.now().UTC().Add(s.leaseTTL)
	if err := s.repo.RecordLease(ctx, userID, pack.PackID, pack.KeyVersion, expiresAt); err != nil {
		return nil, err
	}

	return &LeaseResponse{
		PackID:         pack.PackID,
		KeyVersion:     pack.KeyVersion,
		DEKB64:         base64.StdEncoding.EncodeToString(dek),
		LeaseExpiresAt: expiresAt,
		TTLHours:       int(s.leaseTTL / time.Hour),
	}, nil
}

// PublishEntries creates a new pack (with a freshly generated KEK-wrapped DEK)
// or updates an existing pack, increments the monotonic version, and persists entries
// (including tombstones where Deleted is true).
func (s *Service) PublishEntries(
	ctx context.Context,
	packID, name, description, schoolScope string,
	inputs []PublishEntryInput,
) (*PublishResult, error) {
	packID = strings.TrimSpace(packID)
	if !isValidPackID(packID) {
		return nil, fmt.Errorf("%w: invalid pack_id", ErrInvalidInput)
	}
	name = strings.TrimSpace(name)
	description = strings.TrimSpace(description)
	schoolScope = strings.TrimSpace(schoolScope)

	existing, err := s.repo.GetPack(ctx, packID)
	if err != nil && !errors.Is(err, ErrPackNotFound) {
		return nil, err
	}

	now := s.now().UTC()
	var pack PackRecord
	if existing == nil {
		if name == "" {
			return nil, fmt.Errorf("%w: name is required for a new pack", ErrInvalidInput)
		}
		if schoolScope == "" {
			schoolScope = "all"
		}
		dek, err := GenerateDEK()
		if err != nil {
			return nil, err
		}
		wrapped, err := WrapDEK(s.kek, dek)
		clear(dek)
		if err != nil {
			return nil, err
		}
		pack = PackRecord{
			PackID:         packID,
			Name:           name,
			Description:    description,
			SchoolScope:    schoolScope,
			CurrentVersion: 0,
			KeyVersion:     1,
			DEKWrapped:     wrapped,
			SigningPubKey:  s.signingPubKeyB64,
			Active:         true,
			CreatedAt:      now,
			UpdatedAt:      now,
		}
	} else {
		pack = *existing
		if name != "" {
			pack.Name = name
		}
		if description != "" {
			pack.Description = description
		}
		if schoolScope != "" {
			pack.SchoolScope = schoolScope
		}
		pack.SigningPubKey = s.signingPubKeyB64
		pack.UpdatedAt = now
	}

	entries := make([]Entry, 0, len(inputs))
	if len(inputs) > 0 {
		newVersion := pack.CurrentVersion + 1
		seenIDs := make(map[string]struct{}, len(inputs))
		for _, in := range inputs {
			entryID := strings.TrimSpace(in.EntryID)
			if entryID == "" {
				return nil, fmt.Errorf("%w: entry_id is required", ErrInvalidInput)
			}
			if _, dup := seenIDs[entryID]; dup {
				return nil, fmt.Errorf("%w: duplicate entry_id %q in batch", ErrInvalidInput, entryID)
			}
			seenIDs[entryID] = struct{}{}

			if !in.Deleted && strings.TrimSpace(in.Title) == "" {
				return nil, fmt.Errorf("%w: title is required for non-deleted entry %q", ErrInvalidInput, entryID)
			}

			category := strings.TrimSpace(in.Category)
			if category == "" {
				category = "general"
			}

			entries = append(entries, Entry{
				EntryID:   entryID,
				Version:   newVersion,
				Category:  category,
				Title:     in.Title,
				Content:   in.Content,
				SourceRef: in.SourceRef,
				Tags:      in.Tags,
				Deleted:   in.Deleted,
				UpdatedAt: now,
			})
		}
		pack.CurrentVersion = newVersion
	}

	// Upsert pack first so kb_pack_entries FK constraint is always satisfied.
	if err := s.repo.UpsertPack(ctx, pack); err != nil {
		return nil, err
	}
	if len(entries) > 0 {
		if err := s.repo.UpsertEntries(ctx, pack.PackID, entries); err != nil {
			return nil, err
		}
	}

	return &PublishResult{
		PackID:        pack.PackID,
		Version:       pack.CurrentVersion,
		KeyVersion:    pack.KeyVersion,
		EntriesCount:  len(entries),
		SigningPubKey: s.signingPubKeyB64,
	}, nil
}

func (s *Service) requireEntitlement(ctx context.Context, userID string) error {
	if strings.TrimSpace(userID) == "" {
		return ErrEntitlementExpired
	}
	if s.entitlements == nil {
		return ErrEntitlementExpired
	}
	ok, err := s.entitlements.HasActiveEntitlement(ctx, userID)
	if err != nil {
		return err
	}
	if !ok {
		return ErrEntitlementExpired
	}
	return nil
}

func clampLeaseTTL(ttl time.Duration) time.Duration {
	if ttl <= 0 {
		return DefaultLeaseTTL
	}
	if ttl < MinLeaseTTL {
		return MinLeaseTTL
	}
	if ttl > MaxLeaseTTL {
		return MaxLeaseTTL
	}
	return ttl
}

func isValidPackID(id string) bool {
	if id == "" || len(id) > maxPackIDLen || strings.Contains(id, "..") {
		return false
	}
	c0 := id[0]
	if !((c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') || (c0 >= '0' && c0 <= '9')) {
		return false
	}
	for i := 1; i < len(id); i++ {
		c := id[i]
		isAlphaNum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if !isAlphaNum && c != '-' && c != '_' && c != '.' {
			return false
		}
	}
	return true
}
