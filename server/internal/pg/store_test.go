package pg

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestValidateSchemaColumns(t *testing.T) {
	present := make(map[string]map[string]bool)
	for tbl, cols := range RequiredSchema {
		present[tbl] = make(map[string]bool)
		for _, c := range cols {
			present[tbl][c] = true
		}
	}
	if err := ValidateSchemaColumns(present); err != nil {
		t.Fatalf("complete schema should pass, got: %v", err)
	}

	// Missing one column -> ErrSchemaIncomplete
	delete(present["kb_packs"], "dek_wrapped")
	err := ValidateSchemaColumns(present)
	if !errors.Is(err, ErrSchemaIncomplete) {
		t.Fatalf("expected ErrSchemaIncomplete, got: %v", err)
	}

	// Missing entire table -> ErrSchemaIncomplete
	delete(present, "invite_codes")
	err = ValidateSchemaColumns(present)
	if !errors.Is(err, ErrSchemaIncomplete) {
		t.Fatalf("expected ErrSchemaIncomplete for missing table, got: %v", err)
	}

	// redeem_codes must require code_hash and must NOT require plaintext code column (Issue #128).
	var hasCode, hasCodeHash bool
	for _, col := range RequiredSchema["redeem_codes"] {
		if col == "code" {
			hasCode = true
		}
		if col == "code_hash" {
			hasCodeHash = true
		}
	}
	if hasCode || !hasCodeHash {
		t.Fatalf("RequiredSchema[redeem_codes] = %v, want code_hash without plaintext code", RequiredSchema["redeem_codes"])
	}
}

func TestMemoryStoreInviteAtomicityAndRollback(t *testing.T) {
	ctx := context.Background()
	st := NewMemoryStore()
	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	st.SetClock(func() time.Time { return now })

	exp := now.Add(time.Hour)
	if err := st.InsertInviteCode(ctx, "hash1", "batch-a", "admin", &exp, 1, "test"); err != nil {
		t.Fatalf("InsertInviteCode: %v", err)
	}
	if err := st.InsertInviteCode(ctx, "hash1", "batch-a", "admin", &exp, 1, "dup"); !errors.Is(err, ErrConflict) {
		t.Fatalf("duplicate invite expected ErrConflict, got %v", err)
	}

	// Pre-create user to test rollback of invite consumption on duplicate email.
	if _, err := st.CreateUser(ctx, "dup@example.com", "phc"); err != nil {
		t.Fatalf("CreateUser: %v", err)
	}
	if _, err := st.CreateUserWithInvite(ctx, "DUP@example.com", "phc", "hash1", "ip", "ua"); !errors.Is(err, ErrConflict) {
		t.Fatalf("expected ErrConflict on duplicate email, got %v", err)
	}

	// Invite must STILL be usable because previous email conflict rolled back!
	u, err := st.CreateUserWithInvite(ctx, "fresh@example.com", "phc", "hash1", "iph", "uah")
	if err != nil {
		t.Fatalf("invite should remain unused after email conflict rollback, got %v", err)
	}
	if u.AuthMethod != "invite" {
		t.Fatalf("AuthMethod = %q, want invite", u.AuthMethod)
	}
	if len(st.InviteRedemptions()) != 1 {
		t.Fatalf("expected 1 redemption, got %d", len(st.InviteRedemptions()))
	}

	// Second use exceeds max_uses=1.
	if _, err := st.CreateUserWithInvite(ctx, "second@example.com", "phc", "hash1", "", ""); !errors.Is(err, ErrInvalidInvite) {
		t.Fatalf("exhausted invite expected ErrInvalidInvite, got %v", err)
	}

	// Expired & revoked invites rejected.
	past := now.Add(-time.Minute)
	_ = st.InsertInviteCode(ctx, "expired", "b", "a", &past, 5, "")
	if _, err := st.CreateUserWithInvite(ctx, "x@example.com", "phc", "expired", "", ""); !errors.Is(err, ErrInvalidInvite) {
		t.Fatalf("expired invite expected ErrInvalidInvite, got %v", err)
	}
	_ = st.InsertInviteCode(ctx, "revoked", "b", "a", nil, 5, "")
	st.RevokeInviteCode("revoked")
	if _, err := st.CreateUserWithInvite(ctx, "y@example.com", "phc", "revoked", "", ""); !errors.Is(err, ErrInvalidInvite) {
		t.Fatalf("revoked invite expected ErrInvalidInvite, got %v", err)
	}
}

func TestMemoryStoreRefreshTokenReuseFamilyRevocation(t *testing.T) {
	ctx := context.Background()
	st := NewMemoryStore()
	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	st.SetClock(func() time.Time { return now })

	u, err := st.CreateUser(ctx, "alice@example.com", "hash")
	if err != nil {
		t.Fatalf("CreateUser: %v", err)
	}
	if err := st.CreateTokens(ctx, u.ID, "acc1", now.Add(time.Hour), "ref1", now.Add(24*time.Hour)); err != nil {
		t.Fatalf("CreateTokens: %v", err)
	}

	// Normal rotation: ref1 -> (acc2, ref2).
	rotUser, err := st.RotateRefreshToken(ctx, "ref1", "acc2", now.Add(time.Hour), "ref2", now.Add(24*time.Hour))
	if err != nil || rotUser.ID != u.ID {
		t.Fatalf("RotateRefreshToken failed: user=%+v err=%v", rotUser, err)
	}
	if _, err := st.LookupAccessToken(ctx, "acc2"); err != nil {
		t.Fatalf("acc2 should be active: %v", err)
	}

	// Replay of already-rotated ref1 -> MUST return ErrTokenReused AND revoke acc1, acc2, ref2!
	if _, err := st.RotateRefreshToken(ctx, "ref1", "acc3", now.Add(time.Hour), "ref3", now.Add(24*time.Hour)); !errors.Is(err, ErrTokenReused) {
		t.Fatalf("expected ErrTokenReused on replay, got %v", err)
	}
	if _, err := st.LookupAccessToken(ctx, "acc2"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("acc2 must be revoked after family revocation, got %v", err)
	}
	if _, err := st.LookupAccessToken(ctx, "acc1"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("acc1 must be revoked after family revocation, got %v", err)
	}
	if _, err := st.RotateRefreshToken(ctx, "ref2", "acc4", now.Add(time.Hour), "ref4", now.Add(24*time.Hour)); !errors.Is(err, ErrTokenReused) {
		t.Fatalf("ref2 must also be revoked after family revocation, got %v", err)
	}
}

func TestMemoryStoreDisableUserRevokesTokens(t *testing.T) {
	ctx := context.Background()
	st := NewMemoryStore()
	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	st.SetClock(func() time.Time { return now })

	u, _ := st.CreateUser(ctx, "bob@example.com", "hash")
	_ = st.CreateTokens(ctx, u.ID, "acc", now.Add(time.Hour), "ref", now.Add(24*time.Hour))

	if err := st.DisableUser(ctx, u.ID); err != nil {
		t.Fatalf("DisableUser: %v", err)
	}
	if _, err := st.LookupAccessToken(ctx, "acc"); !errors.Is(err, ErrUserDisabled) {
		t.Fatalf("expected ErrUserDisabled on lookup, got %v", err)
	}
	if _, err := st.RotateRefreshToken(ctx, "ref", "a2", now.Add(time.Hour), "r2", now.Add(24*time.Hour)); !errors.Is(err, ErrTokenReused) && !errors.Is(err, ErrUserDisabled) {
		t.Fatalf("disabled user's revoked refresh token must fail, got %v", err)
	}
}

func TestMemoryStoreRedeemCodeExtensionAndConcurrency(t *testing.T) {
	ctx := context.Background()
	st := NewMemoryStore()
	now := time.Date(2026, 6, 1, 0, 0, 0, 0, time.UTC)
	st.SetClock(func() time.Time { return now })

	u, _ := st.CreateUser(ctx, "plan@example.com", "hash")

	// Empty or whitespace codeHash must be rejected by both InsertRedeemCode and RedeemPlanCode.
	for _, empty := range []string{"", "   "} {
		if err := st.InsertRedeemCode(ctx, empty, "plan_30d", 30, "b1", "admin", nil); err == nil {
			t.Fatalf("InsertRedeemCode(%q) expected error, got nil", empty)
		}
		if _, err := st.RedeemPlanCode(ctx, u.ID, empty, now); !errors.Is(err, ErrInvalidRedeemCode) {
			t.Fatalf("RedeemPlanCode(%q) expected ErrInvalidRedeemCode, got %v", empty, err)
		}
	}

	if err := st.InsertRedeemCode(ctx, "h30a", "plan_30d", 30, "b1", "admin", nil); err != nil {
		t.Fatalf("InsertRedeemCode h30a: %v", err)
	}
	if err := st.InsertRedeemCode(ctx, "h30a", "plan_30d", 30, "b1", "admin", nil); !errors.Is(err, ErrConflict) {
		t.Fatalf("duplicate codeHash expected ErrConflict, got %v", err)
	}
	if err := st.InsertRedeemCode(ctx, "h30b", "plan_30d", 30, "b1", "admin", nil); err != nil {
		t.Fatalf("InsertRedeemCode h30b: %v", err)
	}

	// MemoryStore stores and looks up strictly by codeHash, never plaintext.
	if _, ok := st.redeemCodes["CODE-30A"]; ok {
		t.Fatal("MemoryStore must never store plaintext redeem code")
	}
	if rc, ok := st.redeemCodes["h30a"]; !ok || rc.CodeHash != "h30a" {
		t.Fatalf("MemoryStore missing expected hash entry: %+v", rc)
	}

	// Concurrent race on h30a: exactly ONE goroutine must succeed.
	var wins atomic.Int32
	var wg sync.WaitGroup
	for i := 0; i < 16; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if _, err := st.RedeemPlanCode(ctx, u.ID, "h30a", now); err == nil {
				wins.Add(1)
			}
		}()
	}
	wg.Wait()
	if wins.Load() != 1 {
		t.Fatalf("expected exactly 1 concurrent redemption win, got %d", wins.Load())
	}

	// Second redeem extends active entitlement from +30d to +60d.
	ent2, err := st.RedeemPlanCode(ctx, u.ID, "h30b", now.Add(24*time.Hour))
	if err != nil {
		t.Fatalf("second redeem failed: %v", err)
	}
	wantExp := now.Add(60 * 24 * time.Hour)
	if !ent2.ExpiresAt.Equal(wantExp) {
		t.Fatalf("extended ExpiresAt = %v, want %v", ent2.ExpiresAt, wantExp)
	}

	active, err := st.GetActiveEntitlement(ctx, u.ID, now.Add(24*time.Hour))
	if err != nil || !active.ExpiresAt.Equal(wantExp) {
		t.Fatalf("GetActiveEntitlement = (%+v, %v), want exp %v", active, err, wantExp)
	}
}

func TestMemoryStoreUsageAuditAndKB(t *testing.T) {
	ctx := context.Background()
	st := NewMemoryStore()
	u, _ := st.CreateUser(ctx, "kb@example.com", "hash")

	// Usage upsert idempotency on (user_id, turn_id, round).
	_ = st.UpsertUsageSample(ctx, UsageSample{UserID: u.ID, ReqID: "r1", TurnID: "t1", Round: 1, TokensIn: 10, TokensOut: 5})
	_ = st.UpsertUsageSample(ctx, UsageSample{UserID: u.ID, ReqID: "r2", TurnID: "t1", Round: 1, TokensIn: 11, TokensOut: 7})
	samples := st.UsageSamples()
	if len(samples) != 1 || samples[0].TokensIn != 11 || samples[0].TokensOut != 7 {
		t.Fatalf("unexpected usage samples: %+v", samples)
	}

	// Audit insert.
	_ = st.InsertAuditLog(ctx, AuditEvent{UserID: u.ID, Action: "chat.stream", Decision: "allow", ReqID: "r1"})
	if len(st.AuditLogs()) != 1 {
		t.Fatalf("expected 1 audit log")
	}

	// KB Pack + incremental entries + diff + lease.
	_, err := st.UpsertKBPack(ctx, KBPack{
		PackID:     "ynau-rules",
		Name:       "YNAU Campus Rules",
		KeyVersion: 1,
		DEKWrapped: []byte{1, 2, 3, 4},
		Active:     true,
	})
	if err != nil {
		t.Fatalf("UpsertKBPack: %v", err)
	}
	if err := st.UpsertKBEntries(ctx, "ynau-rules", []KBEntry{
		{EntryID: "e1", Title: "Rule 1", Content: "Body 1"},
		{EntryID: "e2", Title: "Rule 2", Content: "Body 2"},
	}, 1); err != nil {
		t.Fatalf("UpsertKBEntries v1: %v", err)
	}
	if err := st.UpsertKBEntries(ctx, "ynau-rules", []KBEntry{
		{EntryID: "e2", Title: "Rule 2 deleted", Deleted: true},
		{EntryID: "e3", Title: "Rule 3", Content: "Body 3"},
	}, 2); err != nil {
		t.Fatalf("UpsertKBEntries v2: %v", err)
	}

	diff, err := st.GetKBDiffEntries(ctx, "ynau-rules", 1)
	if err != nil || len(diff) != 2 {
		t.Fatalf("GetKBDiffEntries(since=1) = (%+v, %v), want 2 entries", diff, err)
	}
	pack, err := st.GetKBPack(ctx, "ynau-rules")
	if err != nil || pack.CurrentVersion != 2 {
		t.Fatalf("pack CurrentVersion = %d, want 2", pack.CurrentVersion)
	}

	lease, err := st.RecordKBLease(ctx, KBLeaseRecord{
		UserID:     u.ID,
		PackID:     "ynau-rules",
		KeyVersion: 1,
		ExpiresAt:  time.Now().UTC().Add(48 * time.Hour),
	})
	if err != nil || lease.ID != 1 {
		t.Fatalf("RecordKBLease = (%+v, %v)", lease, err)
	}
}

func TestMemoryStoreConcurrentInviteRace(t *testing.T) {
	ctx := context.Background()
	st := NewMemoryStore()
	_ = st.InsertInviteCode(ctx, "one-shot-hash", "race", "admin", nil, 1, "")

	var wins atomic.Int32
	var wg sync.WaitGroup
	for i := 0; i < 16; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			email := string(rune('a'+idx)) + "@example.com"
			if _, err := st.CreateUserWithInvite(ctx, email, "phc", "one-shot-hash", "", ""); err == nil {
				wins.Add(1)
			}
		}(i)
	}
	wg.Wait()
	if wins.Load() != 1 {
		t.Fatalf("expected exactly 1 concurrent invite win, got %d", wins.Load())
	}
}
