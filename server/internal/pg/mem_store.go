package pg

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"sort"
	"strings"
	"sync"
	"time"
)

var (
	_ Store = (*PGStore)(nil)
	_ Store = (*MemoryStore)(nil)
)

type tokenRow struct {
	UserID    string
	TokenHash string
	ExpiresAt time.Time
	RevokedAt *time.Time
	CreatedAt time.Time
}

type usageKey struct {
	UserID string
	TurnID string
	Round  int16
}

// MemoryStore is a thread-safe in-memory implementation of Store mirroring
// PGStore's atomic transaction semantics for deterministic unit/race testing
// and no-DB smoke mode.
type MemoryStore struct {
	mu                sync.RWMutex
	nowFn             func() time.Time
	nextEntID         int64
	nextRedemptionID  int64
	nextAuditID       int64
	nextLeaseID       int64
	usersByID         map[string]*User
	userIDByEmail     map[string]string
	accessTokens      map[string]*tokenRow
	refreshTokens     map[string]*tokenRow
	invites           map[string]*InviteCode
	inviteRedemptions []InviteRedemption
	entitlements      map[string][]Entitlement // keyed by userID
	redeemCodes       map[string]*RedeemCode   // keyed by code
	redeemByHash      map[string]string        // codeHash -> code
	usageSamples      map[usageKey]UsageSample
	auditLogs         []AuditEvent
	kbPacks           map[string]*KBPack
	kbEntries         map[string]map[string]KBEntry // packID -> entryID -> entry
	kbLeases          []KBLeaseRecord
}

// NewMemoryStore creates an initialized in-memory Store.
func NewMemoryStore() *MemoryStore {
	return &MemoryStore{
		nowFn:         func() time.Time { return time.Now().UTC() },
		usersByID:     make(map[string]*User),
		userIDByEmail: make(map[string]string),
		accessTokens:  make(map[string]*tokenRow),
		refreshTokens: make(map[string]*tokenRow),
		invites:       make(map[string]*InviteCode),
		entitlements:  make(map[string][]Entitlement),
		redeemCodes:   make(map[string]*RedeemCode),
		redeemByHash:  make(map[string]string),
		usageSamples:  make(map[usageKey]UsageSample),
		kbPacks:       make(map[string]*KBPack),
		kbEntries:     make(map[string]map[string]KBEntry),
	}
}

// SetClock overrides the clock used by MemoryStore (useful in unit tests).
func (m *MemoryStore) SetClock(fn func() time.Time) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if fn == nil {
		m.nowFn = func() time.Time { return time.Now().UTC() }
		return
	}
	m.nowFn = fn
}

func (m *MemoryStore) now() time.Time {
	return m.nowFn().UTC()
}

func (m *MemoryStore) Ping(context.Context) error        { return nil }
func (m *MemoryStore) CheckSchema(context.Context) error { return nil }
func (m *MemoryStore) Close()                            {}

func cloneUser(u *User) User {
	cp := *u
	if u.DisabledAt != nil {
		t := *u.DisabledAt
		cp.DisabledAt = &t
	}
	return cp
}

func cloneKBPack(p *KBPack) KBPack {
	cp := *p
	if p.DEKWrapped != nil {
		cp.DEKWrapped = append([]byte(nil), p.DEKWrapped...)
	}
	return cp
}

func newUUID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	var out [36]byte
	hex.Encode(out[0:8], b[0:4])
	out[8] = '-'
	hex.Encode(out[9:13], b[4:6])
	out[13] = '-'
	hex.Encode(out[14:18], b[6:8])
	out[18] = '-'
	hex.Encode(out[19:23], b[8:10])
	out[23] = '-'
	hex.Encode(out[24:36], b[10:16])
	return string(out[:])
}

func (m *MemoryStore) CreateUserWithInvite(_ context.Context, email, passwordHash, inviteCodeHash, ipHash, uaHash string) (User, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	now := m.now()
	inv, ok := m.invites[inviteCodeHash]
	if !ok || inv.RevokedAt != nil || (inv.ExpiresAt != nil && !inv.ExpiresAt.After(now)) || inv.UsedCount >= inv.MaxUses {
		return User{}, ErrInvalidInvite
	}

	emailKey := strings.ToLower(email)
	if _, exists := m.userIDByEmail[emailKey]; exists {
		// Mirror PG transaction rollback: do NOT consume invite on duplicate email.
		return User{}, ErrConflict
	}

	inv.UsedCount++
	u := &User{
		ID:           newUUID(),
		Email:        email,
		PasswordHash: passwordHash,
		AuthMethod:   "invite",
		CreatedAt:    now,
	}
	m.usersByID[u.ID] = u
	m.userIDByEmail[emailKey] = u.ID

	m.nextRedemptionID++
	m.inviteRedemptions = append(m.inviteRedemptions, InviteRedemption{
		ID:         m.nextRedemptionID,
		UserID:     u.ID,
		CodeHash:   inviteCodeHash,
		RedeemedAt: now,
		IPHash:     ipHash,
		UAHash:     uaHash,
	})
	return cloneUser(u), nil
}

func (m *MemoryStore) CreateUser(_ context.Context, email, passwordHash string) (User, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	emailKey := strings.ToLower(email)
	if _, exists := m.userIDByEmail[emailKey]; exists {
		return User{}, ErrConflict
	}

	now := m.now()
	u := &User{
		ID:           newUUID(),
		Email:        email,
		PasswordHash: passwordHash,
		AuthMethod:   "invite",
		CreatedAt:    now,
	}
	m.usersByID[u.ID] = u
	m.userIDByEmail[emailKey] = u.ID
	return cloneUser(u), nil
}

func (m *MemoryStore) GetUserByEmail(_ context.Context, normalizedEmail string) (User, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	id, ok := m.userIDByEmail[strings.ToLower(normalizedEmail)]
	if !ok {
		return User{}, ErrNotFound
	}
	return cloneUser(m.usersByID[id]), nil
}

func (m *MemoryStore) GetUserByID(_ context.Context, id string) (User, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	u, ok := m.usersByID[id]
	if !ok {
		return User{}, ErrNotFound
	}
	return cloneUser(u), nil
}

func (m *MemoryStore) revokeAllLocked(userID string, now time.Time) {
	for _, tok := range m.accessTokens {
		if tok.UserID == userID && tok.RevokedAt == nil {
			t := now
			tok.RevokedAt = &t
		}
	}
	for _, tok := range m.refreshTokens {
		if tok.UserID == userID && tok.RevokedAt == nil {
			t := now
			tok.RevokedAt = &t
		}
	}
}

func (m *MemoryStore) DisableUser(_ context.Context, userID string) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	u, ok := m.usersByID[userID]
	if !ok {
		return ErrNotFound
	}
	now := m.now()
	if u.DisabledAt == nil {
		t := now
		u.DisabledAt = &t
	}
	m.revokeAllLocked(userID, now)
	return nil
}

func (m *MemoryStore) CreateTokens(_ context.Context, userID, accessHash string, accessExp time.Time, refreshHash string, refreshExp time.Time) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	if _, ok := m.usersByID[userID]; !ok {
		return ErrNotFound
	}
	if _, exists := m.accessTokens[accessHash]; exists {
		return ErrConflict
	}
	if _, exists := m.refreshTokens[refreshHash]; exists {
		return ErrConflict
	}
	now := m.now()
	m.accessTokens[accessHash] = &tokenRow{
		UserID:    userID,
		TokenHash: accessHash,
		ExpiresAt: accessExp.UTC(),
		CreatedAt: now,
	}
	m.refreshTokens[refreshHash] = &tokenRow{
		UserID:    userID,
		TokenHash: refreshHash,
		ExpiresAt: refreshExp.UTC(),
		CreatedAt: now,
	}
	return nil
}

func (m *MemoryStore) LookupAccessToken(_ context.Context, tokenHash string) (AccessSession, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	tok, ok := m.accessTokens[tokenHash]
	if !ok {
		return AccessSession{}, ErrNotFound
	}
	u, ok := m.usersByID[tok.UserID]
	if !ok {
		return AccessSession{}, ErrNotFound
	}
	if u.DisabledAt != nil {
		return AccessSession{}, ErrUserDisabled
	}
	if tok.RevokedAt != nil {
		return AccessSession{}, ErrNotFound
	}
	if !tok.ExpiresAt.After(m.now()) {
		return AccessSession{}, ErrTokenExpired
	}
	return AccessSession{
		UserID:    u.ID,
		Email:     u.Email,
		ExpiresAt: tok.ExpiresAt,
	}, nil
}

func (m *MemoryStore) RotateRefreshToken(_ context.Context, oldHash, newAccessHash string, newAccessExp time.Time, newRefreshHash string, newRefreshExp time.Time) (User, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	rt, ok := m.refreshTokens[oldHash]
	if !ok {
		return User{}, ErrNotFound
	}
	u, ok := m.usersByID[rt.UserID]
	if !ok {
		return User{}, ErrNotFound
	}
	now := m.now()

	// CRITICAL: Refresh token reuse detection -> revoke entire user token family.
	if rt.RevokedAt != nil {
		m.revokeAllLocked(u.ID, now)
		return User{}, ErrTokenReused
	}
	if u.DisabledAt != nil {
		m.revokeAllLocked(u.ID, now)
		return User{}, ErrUserDisabled
	}
	if !rt.ExpiresAt.After(now) {
		return User{}, ErrTokenExpired
	}

	revoked := now
	rt.RevokedAt = &revoked
	m.accessTokens[newAccessHash] = &tokenRow{
		UserID:    u.ID,
		TokenHash: newAccessHash,
		ExpiresAt: newAccessExp.UTC(),
		CreatedAt: now,
	}
	m.refreshTokens[newRefreshHash] = &tokenRow{
		UserID:    u.ID,
		TokenHash: newRefreshHash,
		ExpiresAt: newRefreshExp.UTC(),
		CreatedAt: now,
	}
	return cloneUser(u), nil
}

func (m *MemoryStore) RevokeAccessToken(_ context.Context, tokenHash string) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	if tok, ok := m.accessTokens[tokenHash]; ok && tok.RevokedAt == nil {
		t := m.now()
		tok.RevokedAt = &t
	}
	return nil
}

func (m *MemoryStore) RevokeAllUserTokens(_ context.Context, userID string) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	m.revokeAllLocked(userID, m.now())
	return nil
}

func (m *MemoryStore) InsertInviteCode(_ context.Context, codeHash, batch, issuedBy string, expiresAt *time.Time, maxUses int, note string) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	if _, exists := m.invites[codeHash]; exists {
		return ErrConflict
	}
	if maxUses < 1 {
		maxUses = 1
	}
	var expCopy *time.Time
	if expiresAt != nil {
		t := expiresAt.UTC()
		expCopy = &t
	}
	m.invites[codeHash] = &InviteCode{
		CodeHash:  codeHash,
		Batch:     batch,
		IssuedBy:  issuedBy,
		IssuedAt:  m.now(),
		ExpiresAt: expCopy,
		MaxUses:   maxUses,
		UsedCount: 0,
		Note:      note,
	}
	return nil
}

// RevokeInviteCode marks an invite code revoked (helper for tests/admin).
func (m *MemoryStore) RevokeInviteCode(codeHash string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if inv, ok := m.invites[codeHash]; ok && inv.RevokedAt == nil {
		t := m.now()
		inv.RevokedAt = &t
	}
}

func (m *MemoryStore) activeEntitlementLocked(userID string, now time.Time) *Entitlement {
	list := m.entitlements[userID]
	var best *Entitlement
	for i := range list {
		e := list[i]
		if !e.StartsAt.After(now) && e.ExpiresAt.After(now) {
			if best == nil || e.ExpiresAt.After(best.ExpiresAt) {
				cp := e
				best = &cp
			}
		}
	}
	return best
}

func (m *MemoryStore) maxFutureExpiryLocked(userID string, now time.Time) time.Time {
	base := now
	for _, e := range m.entitlements[userID] {
		if e.ExpiresAt.After(base) {
			base = e.ExpiresAt
		}
	}
	return base
}

func (m *MemoryStore) GetActiveEntitlement(_ context.Context, userID string, now time.Time) (*Entitlement, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	ent := m.activeEntitlementLocked(userID, now.UTC())
	if ent == nil {
		return nil, ErrNotFound
	}
	return ent, nil
}

func (m *MemoryStore) RedeemPlanCode(_ context.Context, userID, code, codeHash string, now time.Time) (Entitlement, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	nowUTC := now.UTC()
	u, ok := m.usersByID[userID]
	if !ok {
		return Entitlement{}, ErrNotFound
	}
	if u.DisabledAt != nil {
		return Entitlement{}, ErrUserDisabled
	}

	var rc *RedeemCode
	if codeHash != "" {
		if key, found := m.redeemByHash[codeHash]; found {
			rc = m.redeemCodes[key]
		}
	}
	if rc == nil && code != "" {
		rc = m.redeemCodes[code]
	}
	if rc == nil || rc.UsedBy != nil || rc.UsedAt != nil || rc.RevokedAt != nil || (rc.ExpiresAt != nil && !rc.ExpiresAt.After(nowUTC)) {
		return Entitlement{}, ErrInvalidRedeemCode
	}

	uid := userID
	usedAt := nowUTC
	rc.UsedBy = &uid
	rc.UsedAt = &usedAt

	baseExpiry := m.maxFutureExpiryLocked(userID, nowUTC)
	newExpiry := baseExpiry.Add(time.Duration(rc.ValidDays) * 24 * time.Hour)

	m.nextEntID++
	ent := Entitlement{
		ID:        m.nextEntID,
		UserID:    userID,
		PlanCode:  rc.PlanCode,
		StartsAt:  nowUTC,
		ExpiresAt: newExpiry,
		Source:    "redeem",
		CreatedAt: nowUTC,
	}
	m.entitlements[userID] = append(m.entitlements[userID], ent)
	return ent, nil
}

func (m *MemoryStore) InsertRedeemCode(_ context.Context, code, codeHash, planCode string, validDays int, batch, issuedBy string, expiresAt *time.Time) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	if validDays <= 0 {
		return errors.New("pg: validDays must be > 0")
	}
	if _, exists := m.redeemCodes[code]; exists {
		return ErrConflict
	}
	if codeHash != "" {
		if _, exists := m.redeemByHash[codeHash]; exists {
			return ErrConflict
		}
	}
	if batch == "" {
		batch = "default"
	}
	if issuedBy == "" {
		issuedBy = "admin"
	}
	var expCopy *time.Time
	if expiresAt != nil {
		t := expiresAt.UTC()
		expCopy = &t
	}
	m.redeemCodes[code] = &RedeemCode{
		Code:      code,
		CodeHash:  codeHash,
		PlanCode:  planCode,
		ValidDays: validDays,
		Batch:     batch,
		IssuedBy:  issuedBy,
		ExpiresAt: expCopy,
		CreatedAt: m.now(),
	}
	if codeHash != "" {
		m.redeemByHash[codeHash] = code
	}
	return nil
}

// RevokeRedeemCode marks a redeem code revoked (helper for tests/admin).
func (m *MemoryStore) RevokeRedeemCode(code string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if rc, ok := m.redeemCodes[code]; ok && rc.RevokedAt == nil {
		t := m.now()
		rc.RevokedAt = &t
	}
}

func (m *MemoryStore) GrantEntitlement(_ context.Context, userID, planCode string, validDays int, source string) (Entitlement, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	if validDays <= 0 {
		return Entitlement{}, errors.New("pg: validDays must be > 0")
	}
	if _, ok := m.usersByID[userID]; !ok {
		return Entitlement{}, ErrNotFound
	}
	if source == "" {
		source = "admin"
	}
	nowUTC := m.now()
	baseExpiry := m.maxFutureExpiryLocked(userID, nowUTC)
	newExpiry := baseExpiry.Add(time.Duration(validDays) * 24 * time.Hour)

	m.nextEntID++
	ent := Entitlement{
		ID:        m.nextEntID,
		UserID:    userID,
		PlanCode:  planCode,
		StartsAt:  nowUTC,
		ExpiresAt: newExpiry,
		Source:    source,
		CreatedAt: nowUTC,
	}
	m.entitlements[userID] = append(m.entitlements[userID], ent)
	return ent, nil
}

func (m *MemoryStore) UpsertUsageSample(_ context.Context, sample UsageSample) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	if sample.Round < 1 {
		sample.Round = 1
	}
	if sample.Channel == "" {
		sample.Channel = "plan"
	}
	if sample.CreatedAt.IsZero() {
		sample.CreatedAt = m.now()
	}
	key := usageKey{UserID: sample.UserID, TurnID: sample.TurnID, Round: sample.Round}
	m.usageSamples[key] = sample
	return nil
}

func (m *MemoryStore) InsertAuditLog(_ context.Context, ev AuditEvent) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	m.nextAuditID++
	ev.ID = m.nextAuditID
	if ev.CreatedAt.IsZero() {
		ev.CreatedAt = m.now()
	}
	m.auditLogs = append(m.auditLogs, ev)
	return nil
}

func (m *MemoryStore) ListActiveKBPacks(_ context.Context) ([]KBPack, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	out := make([]KBPack, 0, len(m.kbPacks))
	for _, p := range m.kbPacks {
		if p.Active {
			out = append(out, cloneKBPack(p))
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].PackID < out[j].PackID })
	return out, nil
}

func (m *MemoryStore) GetKBPack(_ context.Context, packID string) (KBPack, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	p, ok := m.kbPacks[packID]
	if !ok {
		return KBPack{}, ErrNotFound
	}
	return cloneKBPack(p), nil
}

func (m *MemoryStore) UpsertKBPack(_ context.Context, pack KBPack) (KBPack, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	if pack.PackID == "" {
		return KBPack{}, errors.New("pg: empty pack_id")
	}
	if pack.KeyVersion < 1 {
		pack.KeyVersion = 1
	}
	if pack.SchoolScope == "" {
		pack.SchoolScope = "all"
	}
	now := m.now()
	existing, ok := m.kbPacks[pack.PackID]
	if ok {
		if existing.CurrentVersion > pack.CurrentVersion {
			pack.CurrentVersion = existing.CurrentVersion
		}
		pack.CreatedAt = existing.CreatedAt
	} else {
		pack.CreatedAt = now
	}
	pack.UpdatedAt = now
	cp := cloneKBPack(&pack)
	m.kbPacks[pack.PackID] = &cp
	if m.kbEntries[pack.PackID] == nil {
		m.kbEntries[pack.PackID] = make(map[string]KBEntry)
	}
	return cloneKBPack(&cp), nil
}

func (m *MemoryStore) UpsertKBEntries(_ context.Context, packID string, entries []KBEntry, newVersion int64) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	if newVersion < 1 {
		return errors.New("pg: newVersion must be >= 1")
	}
	pack, ok := m.kbPacks[packID]
	if !ok {
		return ErrNotFound
	}
	if m.kbEntries[packID] == nil {
		m.kbEntries[packID] = make(map[string]KBEntry)
	}
	now := m.now()
	for _, e := range entries {
		e.PackID = packID
		if e.Version < 1 {
			e.Version = newVersion
		}
		if e.Category == "" {
			e.Category = "general"
		}
		e.UpdatedAt = now
		m.kbEntries[packID][e.EntryID] = e
	}
	if newVersion > pack.CurrentVersion {
		pack.CurrentVersion = newVersion
	}
	pack.UpdatedAt = now
	return nil
}

func (m *MemoryStore) GetKBDiffEntries(_ context.Context, packID string, sinceVersion int64) ([]KBEntry, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	entriesMap := m.kbEntries[packID]
	var out []KBEntry
	for _, e := range entriesMap {
		if e.Version > sinceVersion {
			out = append(out, e)
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Version != out[j].Version {
			return out[i].Version < out[j].Version
		}
		return out[i].EntryID < out[j].EntryID
	})
	return out, nil
}

func (m *MemoryStore) RecordKBLease(_ context.Context, lease KBLeaseRecord) (KBLeaseRecord, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	if _, ok := m.usersByID[lease.UserID]; !ok {
		return KBLeaseRecord{}, fmt.Errorf("pg: lease user not found: %w", ErrNotFound)
	}
	if _, ok := m.kbPacks[lease.PackID]; !ok {
		return KBLeaseRecord{}, fmt.Errorf("pg: lease pack not found: %w", ErrNotFound)
	}
	m.nextLeaseID++
	lease.ID = m.nextLeaseID
	lease.IssuedAt = m.now()
	lease.ExpiresAt = lease.ExpiresAt.UTC()
	m.kbLeases = append(m.kbLeases, lease)
	return lease, nil
}

// Inspection helpers for unit tests.

func (m *MemoryStore) UsageSamples() []UsageSample {
	m.mu.RLock()
	defer m.mu.RUnlock()
	out := make([]UsageSample, 0, len(m.usageSamples))
	for _, v := range m.usageSamples {
		out = append(out, v)
	}
	return out
}

func (m *MemoryStore) AuditLogs() []AuditEvent {
	m.mu.RLock()
	defer m.mu.RUnlock()
	out := make([]AuditEvent, len(m.auditLogs))
	copy(out, m.auditLogs)
	return out
}

func (m *MemoryStore) InviteRedemptions() []InviteRedemption {
	m.mu.RLock()
	defer m.mu.RUnlock()
	out := make([]InviteRedemption, len(m.inviteRedemptions))
	copy(out, m.inviteRedemptions)
	return out
}

func (m *MemoryStore) KBLeases() []KBLeaseRecord {
	m.mu.RLock()
	defer m.mu.RUnlock()
	out := make([]KBLeaseRecord, len(m.kbLeases))
	copy(out, m.kbLeases)
	return out
}
