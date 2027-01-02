package pg

import (
	"context"
	"errors"
	"time"
)

// Sentinel errors shared by PGStore and MemoryStore.
var (
	ErrNotFound          = errors.New("pg: not found")
	ErrConflict          = errors.New("pg: conflict")
	ErrInvalidInvite     = errors.New("pg: invalid invite code")
	ErrInvalidRedeemCode = errors.New("pg: invalid redeem code")
	ErrTokenReused       = errors.New("pg: refresh token reused")
	ErrTokenExpired      = errors.New("pg: token expired")
	ErrUserDisabled      = errors.New("pg: user disabled")
	ErrSchemaIncomplete  = errors.New("pg: schema incomplete")
)

// User represents a row in the users table.
type User struct {
	ID           string
	Email        string
	PasswordHash string
	AuthMethod   string
	CreatedAt    time.Time
	DisabledAt   *time.Time
}

// TokenPairRecord represents an issued access + refresh token hash pair.
type TokenPairRecord struct {
	UserID           string
	AccessTokenHash  string
	AccessExpiresAt  time.Time
	RefreshTokenHash string
	RefreshExpiresAt time.Time
}

// AccessSession represents a verified, active access token session.
type AccessSession struct {
	UserID    string
	Email     string
	ExpiresAt time.Time
}

// InviteCode represents a row in invite_codes (only SHA-256 hash is stored).
type InviteCode struct {
	CodeHash  string
	Batch     string
	IssuedBy  string
	IssuedAt  time.Time
	ExpiresAt *time.Time
	MaxUses   int
	UsedCount int
	RevokedAt *time.Time
	Note      string
}

// InviteRedemption records an invite code usage event (hashes only).
type InviteRedemption struct {
	ID         int64
	UserID     string
	CodeHash   string
	RedeemedAt time.Time
	IPHash     string
	UAHash     string
}

// Entitlement represents a time-based plan grant in entitlements.
type Entitlement struct {
	ID        int64
	UserID    string
	PlanCode  string
	StartsAt  time.Time
	ExpiresAt time.Time
	Source    string
	CreatedAt time.Time
}

// RedeemCode represents a plan redemption code in redeem_codes (only SHA-256 hash is stored).
type RedeemCode struct {
	CodeHash  string
	PlanCode  string
	ValidDays int
	Batch     string
	IssuedBy  string
	ExpiresAt *time.Time
	RevokedAt *time.Time
	UsedBy    *string
	UsedAt    *time.Time
	CreatedAt time.Time
}

// UsageSample represents a sampled per-round usage row in usage_samples.
type UsageSample struct {
	UserID    string
	ReqID     string
	TurnID    string
	Model     string
	Protocol  string
	Channel   string // "byok" | "plan"
	Round     int16
	TokensIn  int
	TokensOut int
	Estimated bool
	CreatedAt time.Time
}

// AuditEvent represents a row in audit_logs.
type AuditEvent struct {
	ID        int64
	UserID    string // optional
	Action    string
	Target    string // optional
	Decision  string // "allow" | "deny" | "error"
	Reason    string // optional
	ReqID     string // optional
	CreatedAt time.Time
}

// KBPack represents commercial encrypted knowledge pack metadata in kb_packs.
type KBPack struct {
	PackID         string
	Name           string
	Description    string
	SchoolScope    string
	CurrentVersion int64
	KeyVersion     int
	DEKWrapped     []byte
	SigningPubKey  string
	Active         bool
	CreatedAt      time.Time
	UpdatedAt      time.Time
}

// KBEntry represents a versioned entry (or tombstone) in kb_pack_entries.
type KBEntry struct {
	PackID    string
	EntryID   string
	Version   int64
	Category  string
	Title     string
	Content   string
	SourceRef string
	Tags      string
	Deleted   bool
	UpdatedAt time.Time
}

// KBLeaseRecord represents a DEK lease audit row in kb_leases.
type KBLeaseRecord struct {
	ID         int64
	UserID     string
	PackID     string
	KeyVersion int
	ExpiresAt  time.Time
	IssuedAt   time.Time
}

// LifecycleStore manages database health checks, schema verification, and shutdown.
type LifecycleStore interface {
	Ping(ctx context.Context) error
	CheckSchema(ctx context.Context) error
	Close()
}

// UserStore manages user account persistence.
type UserStore interface {
	CreateUserWithInvite(ctx context.Context, email, passwordHash, inviteCodeHash, ipHash, uaHash string) (User, error)
	CreateUser(ctx context.Context, email, passwordHash string) (User, error)
	GetUserByEmail(ctx context.Context, normalizedEmail string) (User, error)
	GetUserByID(ctx context.Context, id string) (User, error)
	DisableUser(ctx context.Context, userID string) error
}

// TokenStore manages access and refresh token persistence and rotation.
type TokenStore interface {
	CreateTokens(ctx context.Context, userID, accessHash string, accessExp time.Time, refreshHash string, refreshExp time.Time) error
	LookupAccessToken(ctx context.Context, tokenHash string) (AccessSession, error)
	RotateRefreshToken(ctx context.Context, oldHash, newAccessHash string, newAccessExp time.Time, newRefreshHash string, newRefreshExp time.Time) (User, error)
	RevokeAccessToken(ctx context.Context, tokenHash string) error
	RevokeAllUserTokens(ctx context.Context, userID string) error
}

// InviteStore manages invite code issuance.
type InviteStore interface {
	InsertInviteCode(ctx context.Context, codeHash, batch, issuedBy string, expiresAt *time.Time, maxUses int, note string) error
}

// EntitlementStore manages plan entitlements and redeem codes.
type EntitlementStore interface {
	GetActiveEntitlement(ctx context.Context, userID string, now time.Time) (*Entitlement, error)
	RedeemPlanCode(ctx context.Context, userID, codeHash string, now time.Time) (Entitlement, error)
	InsertRedeemCode(ctx context.Context, codeHash, planCode string, validDays int, batch, issuedBy string, expiresAt *time.Time) error
	GrantEntitlement(ctx context.Context, userID, planCode string, validDays int, source string) (Entitlement, error)
}

// AccountingStore manages sampled usage rows and audit logs.
type AccountingStore interface {
	UpsertUsageSample(ctx context.Context, sample UsageSample) error
	InsertAuditLog(ctx context.Context, ev AuditEvent) error
}

// KBStore manages commercial knowledge base packs, entries, and DEK leases.
type KBStore interface {
	ListActiveKBPacks(ctx context.Context) ([]KBPack, error)
	GetKBPack(ctx context.Context, packID string) (KBPack, error)
	UpsertKBPack(ctx context.Context, pack KBPack) (KBPack, error)
	UpsertKBEntries(ctx context.Context, packID string, entries []KBEntry, newVersion int64) error
	GetKBDiffEntries(ctx context.Context, packID string, sinceVersion int64) ([]KBEntry, error)
	RecordKBLease(ctx context.Context, lease KBLeaseRecord) (KBLeaseRecord, error)
}

// Store composes all narrow persistence sub-interfaces required across auth,
// entitlement, accounting, kb, httpapi, and admin-cli.
type Store interface {
	LifecycleStore
	UserStore
	TokenStore
	InviteStore
	EntitlementStore
	AccountingStore
	KBStore
}
