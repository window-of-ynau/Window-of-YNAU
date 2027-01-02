package pg

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

// PGStore implements Store backed by PostgreSQL via pgxpool.
type PGStore struct {
	pool *pgxpool.Pool
	now  func() time.Time
}

// NewPGStore connects to PostgreSQL, verifies connectivity via Ping, and checks
// that the required schema from migrations 0001..0011 is present.
func NewPGStore(ctx context.Context, databaseURL string) (*PGStore, error) {
	if strings.TrimSpace(databaseURL) == "" {
		return nil, errors.New("pg: empty database URL")
	}
	cfg, err := pgxpool.ParseConfig(databaseURL)
	if err != nil {
		return nil, fmt.Errorf("pg: parse pool config: %w", err)
	}
	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		return nil, fmt.Errorf("pg: create pool: %w", err)
	}
	store := &PGStore{
		pool: pool,
		now:  func() time.Time { return time.Now().UTC() },
	}
	if err := store.Ping(ctx); err != nil {
		pool.Close()
		return nil, fmt.Errorf("pg: ping failed: %w", err)
	}
	if err := store.CheckSchema(ctx); err != nil {
		pool.Close()
		return nil, err
	}
	return store, nil
}

// NewPGStoreFromPool wraps an existing pgxpool.Pool (useful for integration tests).
func NewPGStoreFromPool(pool *pgxpool.Pool) *PGStore {
	return &PGStore{
		pool: pool,
		now:  func() time.Time { return time.Now().UTC() },
	}
}

func (s *PGStore) Ping(ctx context.Context) error {
	return s.pool.Ping(ctx)
}

func (s *PGStore) Close() {
	if s.pool != nil {
		s.pool.Close()
	}
}

func isUniqueViolation(err error) bool {
	var pgErr *pgconn.PgError
	return errors.As(err, &pgErr) && pgErr.Code == "23505"
}

func (s *PGStore) CreateUserWithInvite(ctx context.Context, email, passwordHash, inviteCodeHash, ipHash, uaHash string) (User, error) {
	tx, err := s.pool.BeginTx(ctx, pgx.TxOptions{})
	if err != nil {
		return User{}, fmt.Errorf("pg: begin tx: %w", err)
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var consumedHash string
	err = tx.QueryRow(ctx, `
		UPDATE invite_codes
		   SET used_count = used_count + 1
		 WHERE code_hash = $1
		   AND revoked_at IS NULL
		   AND (expires_at IS NULL OR expires_at > now())
		   AND used_count < max_uses
		 RETURNING code_hash
	`, inviteCodeHash).Scan(&consumedHash)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return User{}, ErrInvalidInvite
		}
		return User{}, fmt.Errorf("pg: consume invite code: %w", err)
	}

	var u User
	err = tx.QueryRow(ctx, `
		INSERT INTO users (email, password_hash, auth_method)
		VALUES ($1, $2, 'invite')
		RETURNING id::text, email, COALESCE(password_hash, ''), auth_method, created_at, disabled_at
	`, email, passwordHash).Scan(&u.ID, &u.Email, &u.PasswordHash, &u.AuthMethod, &u.CreatedAt, &u.DisabledAt)
	if err != nil {
		if isUniqueViolation(err) {
			return User{}, ErrConflict
		}
		return User{}, fmt.Errorf("pg: insert user: %w", err)
	}

	_, err = tx.Exec(ctx, `
		INSERT INTO invite_redemptions (user_id, code_hash, ip_hash, ua_hash)
		VALUES ($1::uuid, $2, NULLIF($3, ''), NULLIF($4, ''))
	`, u.ID, consumedHash, ipHash, uaHash)
	if err != nil {
		return User{}, fmt.Errorf("pg: insert invite redemption: %w", err)
	}

	if err := tx.Commit(ctx); err != nil {
		return User{}, fmt.Errorf("pg: commit create user with invite: %w", err)
	}
	return u, nil
}

func (s *PGStore) CreateUser(ctx context.Context, email, passwordHash string) (User, error) {
	var u User
	err := s.pool.QueryRow(ctx, `
		INSERT INTO users (email, password_hash, auth_method)
		VALUES ($1, $2, 'invite')
		RETURNING id::text, email, COALESCE(password_hash, ''), auth_method, created_at, disabled_at
	`, email, passwordHash).Scan(&u.ID, &u.Email, &u.PasswordHash, &u.AuthMethod, &u.CreatedAt, &u.DisabledAt)
	if err != nil {
		if isUniqueViolation(err) {
			return User{}, ErrConflict
		}
		return User{}, fmt.Errorf("pg: insert user: %w", err)
	}
	return u, nil
}

func (s *PGStore) GetUserByEmail(ctx context.Context, normalizedEmail string) (User, error) {
	var u User
	err := s.pool.QueryRow(ctx, `
		SELECT id::text, email, COALESCE(password_hash, ''), auth_method, created_at, disabled_at
		  FROM users
		 WHERE lower(email) = lower($1)
	`, normalizedEmail).Scan(&u.ID, &u.Email, &u.PasswordHash, &u.AuthMethod, &u.CreatedAt, &u.DisabledAt)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return User{}, ErrNotFound
		}
		return User{}, fmt.Errorf("pg: get user by email: %w", err)
	}
	return u, nil
}

func (s *PGStore) GetUserByID(ctx context.Context, id string) (User, error) {
	var u User
	err := s.pool.QueryRow(ctx, `
		SELECT id::text, email, COALESCE(password_hash, ''), auth_method, created_at, disabled_at
		  FROM users
		 WHERE id = $1::uuid
	`, id).Scan(&u.ID, &u.Email, &u.PasswordHash, &u.AuthMethod, &u.CreatedAt, &u.DisabledAt)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return User{}, ErrNotFound
		}
		return User{}, fmt.Errorf("pg: get user by id: %w", err)
	}
	return u, nil
}

func (s *PGStore) DisableUser(ctx context.Context, userID string) error {
	tx, err := s.pool.BeginTx(ctx, pgx.TxOptions{})
	if err != nil {
		return fmt.Errorf("pg: begin tx: %w", err)
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var id string
	err = tx.QueryRow(ctx, `
		UPDATE users
		   SET disabled_at = COALESCE(disabled_at, now())
		 WHERE id = $1::uuid
		 RETURNING id::text
	`, userID).Scan(&id)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return ErrNotFound
		}
		return fmt.Errorf("pg: disable user: %w", err)
	}

	if _, err := tx.Exec(ctx, `
		UPDATE access_tokens
		   SET revoked_at = now()
		 WHERE user_id = $1::uuid AND revoked_at IS NULL
	`, userID); err != nil {
		return fmt.Errorf("pg: revoke access tokens on disable: %w", err)
	}

	if _, err := tx.Exec(ctx, `
		UPDATE refresh_tokens
		   SET revoked_at = now()
		 WHERE user_id = $1::uuid AND revoked_at IS NULL
	`, userID); err != nil {
		return fmt.Errorf("pg: revoke refresh tokens on disable: %w", err)
	}

	if err := tx.Commit(ctx); err != nil {
		return fmt.Errorf("pg: commit disable user: %w", err)
	}
	return nil
}

func (s *PGStore) CreateTokens(ctx context.Context, userID, accessHash string, accessExp time.Time, refreshHash string, refreshExp time.Time) error {
	tx, err := s.pool.BeginTx(ctx, pgx.TxOptions{})
	if err != nil {
		return fmt.Errorf("pg: begin tx: %w", err)
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if _, err := tx.Exec(ctx, `
		INSERT INTO access_tokens (user_id, token_hash, expires_at)
		VALUES ($1::uuid, $2, $3)
	`, userID, accessHash, accessExp.UTC()); err != nil {
		return fmt.Errorf("pg: insert access token: %w", err)
	}

	if _, err := tx.Exec(ctx, `
		INSERT INTO refresh_tokens (user_id, token_hash, expires_at)
		VALUES ($1::uuid, $2, $3)
	`, userID, refreshHash, refreshExp.UTC()); err != nil {
		return fmt.Errorf("pg: insert refresh token: %w", err)
	}

	if err := tx.Commit(ctx); err != nil {
		return fmt.Errorf("pg: commit create tokens: %w", err)
	}
	return nil
}

func (s *PGStore) LookupAccessToken(ctx context.Context, tokenHash string) (AccessSession, error) {
	var (
		userID     string
		email      string
		expiresAt  time.Time
		revokedAt  *time.Time
		disabledAt *time.Time
	)
	err := s.pool.QueryRow(ctx, `
		SELECT u.id::text, u.email, at.expires_at, at.revoked_at, u.disabled_at
		  FROM access_tokens at
		  JOIN users u ON u.id = at.user_id
		 WHERE at.token_hash = $1
	`, tokenHash).Scan(&userID, &email, &expiresAt, &revokedAt, &disabledAt)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return AccessSession{}, ErrNotFound
		}
		return AccessSession{}, fmt.Errorf("pg: lookup access token: %w", err)
	}
	if disabledAt != nil {
		return AccessSession{}, ErrUserDisabled
	}
	if revokedAt != nil {
		return AccessSession{}, ErrNotFound
	}
	if !expiresAt.After(s.now()) {
		return AccessSession{}, ErrTokenExpired
	}
	return AccessSession{
		UserID:    userID,
		Email:     email,
		ExpiresAt: expiresAt,
	}, nil
}

func (s *PGStore) RotateRefreshToken(ctx context.Context, oldHash, newAccessHash string, newAccessExp time.Time, newRefreshHash string, newRefreshExp time.Time) (User, error) {
	tx, err := s.pool.BeginTx(ctx, pgx.TxOptions{})
	if err != nil {
		return User{}, fmt.Errorf("pg: begin tx: %w", err)
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var (
		rtID      string
		rtExpires time.Time
		rtRevoked *time.Time
		u         User
	)
	err = tx.QueryRow(ctx, `
		SELECT rt.id::text, rt.expires_at, rt.revoked_at,
		       u.id::text, u.email, COALESCE(u.password_hash, ''), u.auth_method, u.created_at, u.disabled_at
		  FROM refresh_tokens rt
		  JOIN users u ON u.id = rt.user_id
		 WHERE rt.token_hash = $1
		   FOR UPDATE OF rt
	`, oldHash).Scan(&rtID, &rtExpires, &rtRevoked, &u.ID, &u.Email, &u.PasswordHash, &u.AuthMethod, &u.CreatedAt, &u.DisabledAt)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return User{}, ErrNotFound
		}
		return User{}, fmt.Errorf("pg: lookup refresh token: %w", err)
	}

	// CRITICAL: Refresh token reuse detection -> revoke entire token family for this user.
	if rtRevoked != nil {
		if _, err := tx.Exec(ctx, `
			UPDATE access_tokens SET revoked_at = now()
			 WHERE user_id = $1::uuid AND revoked_at IS NULL
		`, u.ID); err != nil {
			return User{}, fmt.Errorf("pg: family revoke access tokens: %w", err)
		}
		if _, err := tx.Exec(ctx, `
			UPDATE refresh_tokens SET revoked_at = now()
			 WHERE user_id = $1::uuid AND revoked_at IS NULL
		`, u.ID); err != nil {
			return User{}, fmt.Errorf("pg: family revoke refresh tokens: %w", err)
		}
		if err := tx.Commit(ctx); err != nil {
			return User{}, fmt.Errorf("pg: commit family revocation: %w", err)
		}
		return User{}, ErrTokenReused
	}

	if u.DisabledAt != nil {
		if _, err := tx.Exec(ctx, `UPDATE access_tokens SET revoked_at = now() WHERE user_id = $1::uuid AND revoked_at IS NULL`, u.ID); err != nil {
			return User{}, fmt.Errorf("pg: revoke disabled access tokens: %w", err)
		}
		if _, err := tx.Exec(ctx, `UPDATE refresh_tokens SET revoked_at = now() WHERE user_id = $1::uuid AND revoked_at IS NULL`, u.ID); err != nil {
			return User{}, fmt.Errorf("pg: revoke disabled refresh tokens: %w", err)
		}
		if err := tx.Commit(ctx); err != nil {
			return User{}, fmt.Errorf("pg: commit disabled revocation: %w", err)
		}
		return User{}, ErrUserDisabled
	}

	if !rtExpires.After(s.now()) {
		return User{}, ErrTokenExpired
	}

	if _, err := tx.Exec(ctx, `
		UPDATE refresh_tokens SET revoked_at = now() WHERE id = $1::uuid
	`, rtID); err != nil {
		return User{}, fmt.Errorf("pg: revoke old refresh token: %w", err)
	}

	if _, err := tx.Exec(ctx, `
		INSERT INTO access_tokens (user_id, token_hash, expires_at)
		VALUES ($1::uuid, $2, $3)
	`, u.ID, newAccessHash, newAccessExp.UTC()); err != nil {
		return User{}, fmt.Errorf("pg: insert rotated access token: %w", err)
	}

	if _, err := tx.Exec(ctx, `
		INSERT INTO refresh_tokens (user_id, token_hash, expires_at)
		VALUES ($1::uuid, $2, $3)
	`, u.ID, newRefreshHash, newRefreshExp.UTC()); err != nil {
		return User{}, fmt.Errorf("pg: insert rotated refresh token: %w", err)
	}

	if err := tx.Commit(ctx); err != nil {
		return User{}, fmt.Errorf("pg: commit rotate refresh token: %w", err)
	}
	return u, nil
}

func (s *PGStore) RevokeAccessToken(ctx context.Context, tokenHash string) error {
	_, err := s.pool.Exec(ctx, `
		UPDATE access_tokens
		   SET revoked_at = now()
		 WHERE token_hash = $1 AND revoked_at IS NULL
	`, tokenHash)
	if err != nil {
		return fmt.Errorf("pg: revoke access token: %w", err)
	}
	return nil
}

func (s *PGStore) RevokeAllUserTokens(ctx context.Context, userID string) error {
	tx, err := s.pool.BeginTx(ctx, pgx.TxOptions{})
	if err != nil {
		return fmt.Errorf("pg: begin tx: %w", err)
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if _, err := tx.Exec(ctx, `
		UPDATE access_tokens SET revoked_at = now()
		 WHERE user_id = $1::uuid AND revoked_at IS NULL
	`, userID); err != nil {
		return fmt.Errorf("pg: revoke user access tokens: %w", err)
	}
	if _, err := tx.Exec(ctx, `
		UPDATE refresh_tokens SET revoked_at = now()
		 WHERE user_id = $1::uuid AND revoked_at IS NULL
	`, userID); err != nil {
		return fmt.Errorf("pg: revoke user refresh tokens: %w", err)
	}
	if err := tx.Commit(ctx); err != nil {
		return fmt.Errorf("pg: commit revoke all tokens: %w", err)
	}
	return nil
}

func (s *PGStore) InsertInviteCode(ctx context.Context, codeHash, batch, issuedBy string, expiresAt *time.Time, maxUses int, note string) error {
	if maxUses < 1 {
		maxUses = 1
	}
	_, err := s.pool.Exec(ctx, `
		INSERT INTO invite_codes (code_hash, batch, issued_by, expires_at, max_uses, note)
		VALUES ($1, $2, $3, $4, $5, NULLIF($6, ''))
	`, codeHash, batch, issuedBy, expiresAt, maxUses, note)
	if err != nil {
		if isUniqueViolation(err) {
			return ErrConflict
		}
		return fmt.Errorf("pg: insert invite code: %w", err)
	}
	return nil
}

func (s *PGStore) GetActiveEntitlement(ctx context.Context, userID string, now time.Time) (*Entitlement, error) {
	var e Entitlement
	err := s.pool.QueryRow(ctx, `
		SELECT id, user_id::text, plan_code, starts_at, expires_at, source, created_at
		  FROM entitlements
		 WHERE user_id = $1::uuid
		   AND starts_at <= $2
		   AND expires_at > $2
		 ORDER BY expires_at DESC
		 LIMIT 1
	`, userID, now.UTC()).Scan(&e.ID, &e.UserID, &e.PlanCode, &e.StartsAt, &e.ExpiresAt, &e.Source, &e.CreatedAt)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, ErrNotFound
		}
		return nil, fmt.Errorf("pg: get active entitlement: %w", err)
	}
	return &e, nil
}

func (s *PGStore) RedeemPlanCode(ctx context.Context, userID, codeHash string, now time.Time) (Entitlement, error) {
	if strings.TrimSpace(codeHash) == "" {
		return Entitlement{}, ErrInvalidRedeemCode
	}

	tx, err := s.pool.BeginTx(ctx, pgx.TxOptions{})
	if err != nil {
		return Entitlement{}, fmt.Errorf("pg: begin tx: %w", err)
	}
	defer func() { _ = tx.Rollback(ctx) }()

	nowUTC := now.UTC()

	// Ensure user exists and is not disabled.
	var disabledAt *time.Time
	err = tx.QueryRow(ctx, `SELECT disabled_at FROM users WHERE id = $1::uuid`, userID).Scan(&disabledAt)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return Entitlement{}, ErrNotFound
		}
		return Entitlement{}, fmt.Errorf("pg: check user for redeem: %w", err)
	}
	if disabledAt != nil {
		return Entitlement{}, ErrUserDisabled
	}

	var (
		planCode  string
		validDays int
		usedBy    *string
		usedAt    *time.Time
		expiresAt *time.Time
		revokedAt *time.Time
	)
	err = tx.QueryRow(ctx, `
		SELECT plan_code, valid_days, used_by::text, used_at, expires_at, revoked_at
		  FROM redeem_codes
		 WHERE code_hash = $1
		   FOR UPDATE
	`, codeHash).Scan(&planCode, &validDays, &usedBy, &usedAt, &expiresAt, &revokedAt)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return Entitlement{}, ErrInvalidRedeemCode
		}
		return Entitlement{}, fmt.Errorf("pg: lock redeem code: %w", err)
	}

	if usedBy != nil || usedAt != nil || revokedAt != nil || (expiresAt != nil && !expiresAt.After(nowUTC)) {
		return Entitlement{}, ErrInvalidRedeemCode
	}

	if _, err := tx.Exec(ctx, `
		UPDATE redeem_codes
		   SET used_by = $1::uuid, used_at = $2
		 WHERE code_hash = $3 AND used_at IS NULL
	`, userID, nowUTC, codeHash); err != nil {
		return Entitlement{}, fmt.Errorf("pg: mark redeem code used: %w", err)
	}

	// Extend from existing active entitlement if present, otherwise start from now.
	baseExpiry := nowUTC
	var existingExpiry time.Time
	err = tx.QueryRow(ctx, `
		SELECT expires_at
		  FROM entitlements
		 WHERE user_id = $1::uuid AND expires_at > $2
		 ORDER BY expires_at DESC
		 LIMIT 1
		   FOR UPDATE
	`, userID, nowUTC).Scan(&existingExpiry)
	if err == nil && existingExpiry.After(baseExpiry) {
		baseExpiry = existingExpiry.UTC()
	} else if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return Entitlement{}, fmt.Errorf("pg: check existing entitlement: %w", err)
	}

	newExpiry := baseExpiry.Add(time.Duration(validDays) * 24 * time.Hour)
	var ent Entitlement
	err = tx.QueryRow(ctx, `
		INSERT INTO entitlements (user_id, plan_code, starts_at, expires_at, source)
		VALUES ($1::uuid, $2, $3, $4, 'redeem')
		RETURNING id, user_id::text, plan_code, starts_at, expires_at, source, created_at
	`, userID, planCode, nowUTC, newExpiry).Scan(
		&ent.ID, &ent.UserID, &ent.PlanCode, &ent.StartsAt, &ent.ExpiresAt, &ent.Source, &ent.CreatedAt,
	)
	if err != nil {
		return Entitlement{}, fmt.Errorf("pg: insert redeemed entitlement: %w", err)
	}

	if err := tx.Commit(ctx); err != nil {
		return Entitlement{}, fmt.Errorf("pg: commit redeem plan code: %w", err)
	}
	return ent, nil
}

func (s *PGStore) InsertRedeemCode(ctx context.Context, codeHash, planCode string, validDays int, batch, issuedBy string, expiresAt *time.Time) error {
	if strings.TrimSpace(codeHash) == "" {
		return errors.New("pg: codeHash must not be empty")
	}
	if validDays <= 0 {
		return errors.New("pg: validDays must be > 0")
	}
	if batch == "" {
		batch = "default"
	}
	if issuedBy == "" {
		issuedBy = "admin"
	}
	_, err := s.pool.Exec(ctx, `
		INSERT INTO redeem_codes (code_hash, plan_code, valid_days, batch, issued_by, expires_at)
		VALUES ($1, $2, $3, $4, $5, $6)
	`, codeHash, planCode, validDays, batch, issuedBy, expiresAt)
	if err != nil {
		if isUniqueViolation(err) {
			return ErrConflict
		}
		return fmt.Errorf("pg: insert redeem code: %w", err)
	}
	return nil
}

func (s *PGStore) GrantEntitlement(ctx context.Context, userID, planCode string, validDays int, source string) (Entitlement, error) {
	if validDays <= 0 {
		return Entitlement{}, errors.New("pg: validDays must be > 0")
	}
	if source == "" {
		source = "admin"
	}
	tx, err := s.pool.BeginTx(ctx, pgx.TxOptions{})
	if err != nil {
		return Entitlement{}, fmt.Errorf("pg: begin tx: %w", err)
	}
	defer func() { _ = tx.Rollback(ctx) }()

	nowUTC := s.now().UTC()
	baseExpiry := nowUTC
	var existingExpiry time.Time
	err = tx.QueryRow(ctx, `
		SELECT expires_at
		  FROM entitlements
		 WHERE user_id = $1::uuid AND expires_at > $2
		 ORDER BY expires_at DESC
		 LIMIT 1
		   FOR UPDATE
	`, userID, nowUTC).Scan(&existingExpiry)
	if err == nil && existingExpiry.After(baseExpiry) {
		baseExpiry = existingExpiry.UTC()
	} else if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return Entitlement{}, fmt.Errorf("pg: check existing entitlement: %w", err)
	}

	newExpiry := baseExpiry.Add(time.Duration(validDays) * 24 * time.Hour)
	var ent Entitlement
	err = tx.QueryRow(ctx, `
		INSERT INTO entitlements (user_id, plan_code, starts_at, expires_at, source)
		VALUES ($1::uuid, $2, $3, $4, $5)
		RETURNING id, user_id::text, plan_code, starts_at, expires_at, source, created_at
	`, userID, planCode, nowUTC, newExpiry, source).Scan(
		&ent.ID, &ent.UserID, &ent.PlanCode, &ent.StartsAt, &ent.ExpiresAt, &ent.Source, &ent.CreatedAt,
	)
	if err != nil {
		return Entitlement{}, fmt.Errorf("pg: insert granted entitlement: %w", err)
	}
	if err := tx.Commit(ctx); err != nil {
		return Entitlement{}, fmt.Errorf("pg: commit grant entitlement: %w", err)
	}
	return ent, nil
}

func (s *PGStore) UpsertUsageSample(ctx context.Context, sample UsageSample) error {
	if sample.Round < 1 {
		sample.Round = 1
	}
	if sample.Channel == "" {
		sample.Channel = "plan"
	}
	_, err := s.pool.Exec(ctx, `
		INSERT INTO usage_samples (user_id, req_id, turn_id, model, protocol, channel, round, tokens_in, tokens_out, estimated)
		VALUES (NULLIF($1, '')::uuid, $2, $3, $4, $5, $6, $7, $8, $9, $10)
		ON CONFLICT (user_id, turn_id, round) DO UPDATE
		   SET req_id     = EXCLUDED.req_id,
		       model      = EXCLUDED.model,
		       protocol   = EXCLUDED.protocol,
		       channel    = EXCLUDED.channel,
		       tokens_in  = EXCLUDED.tokens_in,
		       tokens_out = EXCLUDED.tokens_out,
		       estimated  = EXCLUDED.estimated
	`, sample.UserID, sample.ReqID, sample.TurnID, sample.Model, sample.Protocol, sample.Channel, sample.Round, sample.TokensIn, sample.TokensOut, sample.Estimated)
	if err != nil {
		return fmt.Errorf("pg: upsert usage sample: %w", err)
	}
	return nil
}

func (s *PGStore) InsertAuditLog(ctx context.Context, ev AuditEvent) error {
	_, err := s.pool.Exec(ctx, `
		INSERT INTO audit_logs (user_id, action, target, decision, reason, req_id)
		VALUES (NULLIF($1, '')::uuid, $2, NULLIF($3, ''), $4, NULLIF($5, ''), NULLIF($6, ''))
	`, ev.UserID, ev.Action, ev.Target, ev.Decision, ev.Reason, ev.ReqID)
	if err != nil {
		return fmt.Errorf("pg: insert audit log: %w", err)
	}
	return nil
}

func (s *PGStore) ListActiveKBPacks(ctx context.Context) ([]KBPack, error) {
	rows, err := s.pool.Query(ctx, `
		SELECT pack_id, name, description, school_scope, current_version, key_version,
		       dek_wrapped, signing_pubkey, active, created_at, updated_at
		  FROM kb_packs
		 WHERE active = true
		 ORDER BY pack_id ASC
	`)
	if err != nil {
		return nil, fmt.Errorf("pg: list active kb packs: %w", err)
	}
	defer rows.Close()

	var out []KBPack
	for rows.Next() {
		var p KBPack
		if err := rows.Scan(
			&p.PackID, &p.Name, &p.Description, &p.SchoolScope, &p.CurrentVersion,
			&p.KeyVersion, &p.DEKWrapped, &p.SigningPubKey, &p.Active, &p.CreatedAt, &p.UpdatedAt,
		); err != nil {
			return nil, fmt.Errorf("pg: scan kb pack: %w", err)
		}
		out = append(out, p)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("pg: iterate kb packs: %w", err)
	}
	return out, nil
}

func (s *PGStore) GetKBPack(ctx context.Context, packID string) (KBPack, error) {
	var p KBPack
	err := s.pool.QueryRow(ctx, `
		SELECT pack_id, name, description, school_scope, current_version, key_version,
		       dek_wrapped, signing_pubkey, active, created_at, updated_at
		  FROM kb_packs
		 WHERE pack_id = $1
	`, packID).Scan(
		&p.PackID, &p.Name, &p.Description, &p.SchoolScope, &p.CurrentVersion,
		&p.KeyVersion, &p.DEKWrapped, &p.SigningPubKey, &p.Active, &p.CreatedAt, &p.UpdatedAt,
	)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return KBPack{}, ErrNotFound
		}
		return KBPack{}, fmt.Errorf("pg: get kb pack: %w", err)
	}
	return p, nil
}

func (s *PGStore) UpsertKBPack(ctx context.Context, pack KBPack) (KBPack, error) {
	if pack.KeyVersion < 1 {
		pack.KeyVersion = 1
	}
	if pack.SchoolScope == "" {
		pack.SchoolScope = "all"
	}
	var out KBPack
	err := s.pool.QueryRow(ctx, `
		INSERT INTO kb_packs (pack_id, name, description, school_scope, current_version, key_version, dek_wrapped, signing_pubkey, active)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
		ON CONFLICT (pack_id) DO UPDATE
		   SET name            = EXCLUDED.name,
		       description     = EXCLUDED.description,
		       school_scope    = EXCLUDED.school_scope,
		       current_version = GREATEST(kb_packs.current_version, EXCLUDED.current_version),
		       key_version     = EXCLUDED.key_version,
		       dek_wrapped     = EXCLUDED.dek_wrapped,
		       signing_pubkey  = EXCLUDED.signing_pubkey,
		       active          = EXCLUDED.active,
		       updated_at      = now()
		RETURNING pack_id, name, description, school_scope, current_version, key_version,
		          dek_wrapped, signing_pubkey, active, created_at, updated_at
	`, pack.PackID, pack.Name, pack.Description, pack.SchoolScope, pack.CurrentVersion,
		pack.KeyVersion, pack.DEKWrapped, pack.SigningPubKey, pack.Active).Scan(
		&out.PackID, &out.Name, &out.Description, &out.SchoolScope, &out.CurrentVersion,
		&out.KeyVersion, &out.DEKWrapped, &out.SigningPubKey, &out.Active, &out.CreatedAt, &out.UpdatedAt,
	)
	if err != nil {
		return KBPack{}, fmt.Errorf("pg: upsert kb pack: %w", err)
	}
	return out, nil
}

func (s *PGStore) UpsertKBEntries(ctx context.Context, packID string, entries []KBEntry, newVersion int64) error {
	if newVersion < 1 {
		return errors.New("pg: newVersion must be >= 1")
	}
	tx, err := s.pool.BeginTx(ctx, pgx.TxOptions{})
	if err != nil {
		return fmt.Errorf("pg: begin tx: %w", err)
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var exists string
	if err := tx.QueryRow(ctx, `SELECT pack_id FROM kb_packs WHERE pack_id = $1 FOR UPDATE`, packID).Scan(&exists); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return ErrNotFound
		}
		return fmt.Errorf("pg: lock kb pack: %w", err)
	}

	for _, e := range entries {
		ver := e.Version
		if ver < 1 {
			ver = newVersion
		}
		cat := e.Category
		if cat == "" {
			cat = "general"
		}
		if _, err := tx.Exec(ctx, `
			INSERT INTO kb_pack_entries (pack_id, entry_id, version, category, title, content, source_ref, tags, deleted, updated_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, now())
			ON CONFLICT (pack_id, entry_id) DO UPDATE
			   SET version    = EXCLUDED.version,
			       category   = EXCLUDED.category,
			       title      = EXCLUDED.title,
			       content    = EXCLUDED.content,
			       source_ref = EXCLUDED.source_ref,
			       tags       = EXCLUDED.tags,
			       deleted    = EXCLUDED.deleted,
			       updated_at = now()
		`, packID, e.EntryID, ver, cat, e.Title, e.Content, e.SourceRef, e.Tags, e.Deleted); err != nil {
			return fmt.Errorf("pg: upsert kb entry %q: %w", e.EntryID, err)
		}
	}

	if _, err := tx.Exec(ctx, `
		UPDATE kb_packs
		   SET current_version = GREATEST(current_version, $2),
		       updated_at      = now()
		 WHERE pack_id = $1
	`, packID, newVersion); err != nil {
		return fmt.Errorf("pg: bump kb pack version: %w", err)
	}

	if err := tx.Commit(ctx); err != nil {
		return fmt.Errorf("pg: commit upsert kb entries: %w", err)
	}
	return nil
}

func (s *PGStore) GetKBDiffEntries(ctx context.Context, packID string, sinceVersion int64) ([]KBEntry, error) {
	rows, err := s.pool.Query(ctx, `
		SELECT pack_id, entry_id, version, category, title, content, source_ref, tags, deleted, updated_at
		  FROM kb_pack_entries
		 WHERE pack_id = $1 AND version > $2
		 ORDER BY version ASC, entry_id ASC
	`, packID, sinceVersion)
	if err != nil {
		return nil, fmt.Errorf("pg: get kb diff entries: %w", err)
	}
	defer rows.Close()

	var out []KBEntry
	for rows.Next() {
		var e KBEntry
		if err := rows.Scan(
			&e.PackID, &e.EntryID, &e.Version, &e.Category, &e.Title,
			&e.Content, &e.SourceRef, &e.Tags, &e.Deleted, &e.UpdatedAt,
		); err != nil {
			return nil, fmt.Errorf("pg: scan kb entry: %w", err)
		}
		out = append(out, e)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("pg: iterate kb entries: %w", err)
	}
	return out, nil
}

func (s *PGStore) RecordKBLease(ctx context.Context, lease KBLeaseRecord) (KBLeaseRecord, error) {
	var out KBLeaseRecord
	err := s.pool.QueryRow(ctx, `
		INSERT INTO kb_leases (user_id, pack_id, key_version, expires_at)
		VALUES ($1::uuid, $2, $3, $4)
		RETURNING id, user_id::text, pack_id, key_version, expires_at, issued_at
	`, lease.UserID, lease.PackID, lease.KeyVersion, lease.ExpiresAt.UTC()).Scan(
		&out.ID, &out.UserID, &out.PackID, &out.KeyVersion, &out.ExpiresAt, &out.IssuedAt,
	)
	if err != nil {
		return KBLeaseRecord{}, fmt.Errorf("pg: record kb lease: %w", err)
	}
	return out, nil
}
