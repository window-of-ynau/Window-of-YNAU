package entitlement

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"testing"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/pg"
)

func sha256Hex(s string) string {
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:])
}

func TestEntitlementCheckRedeemAndExtend(t *testing.T) {
	ctx := context.Background()
	st := pg.NewMemoryStore()
	now := time.Date(2026, 8, 1, 0, 0, 0, 0, time.UTC)
	st.SetClock(func() time.Time { return now })

	u, err := st.CreateUser(ctx, "member@ynau.edu.cn", "phc")
	if err != nil {
		t.Fatalf("CreateUser: %v", err)
	}

	svc := NewService(st, ServiceConfig{
		Required:      true,
		AllowedModels: []string{"deepseek-*", "mock-ok"},
		Now:           func() time.Time { return now },
	})

	// No plan yet -> ErrEntitlementExpired.
	if _, err := svc.CheckActive(ctx, u.ID); !errors.Is(err, ErrEntitlementExpired) {
		t.Fatalf("expected ErrEntitlementExpired before redeem, got %v", err)
	}

	// Bad redeem code -> ErrInvalidRedeemCode.
	if _, err := svc.Redeem(ctx, u.ID, "NO-SUCH-CODE"); !errors.Is(err, ErrInvalidRedeemCode) {
		t.Fatalf("expected ErrInvalidRedeemCode, got %v", err)
	}

	// Insert & redeem first 30d code.
	code1 := "YNAU-PLAN-30-AAA"
	if err := st.InsertRedeemCode(ctx, code1, sha256Hex(code1), "plan_30d", 30, "batch1", "admin", nil); err != nil {
		t.Fatalf("InsertRedeemCode: %v", err)
	}
	ent1, err := svc.Redeem(ctx, u.ID, " "+code1+" ")
	if err != nil {
		t.Fatalf("Redeem code1: %v", err)
	}
	want1 := now.Add(30 * 24 * time.Hour)
	if !ent1.ExpiresAt.Equal(want1) {
		t.Fatalf("ent1.ExpiresAt = %v, want %v", ent1.ExpiresAt, want1)
	}

	// Re-redeeming same code fails with ErrInvalidRedeemCode.
	if _, err := svc.Redeem(ctx, u.ID, code1); !errors.Is(err, ErrInvalidRedeemCode) {
		t.Fatalf("re-redeem expected ErrInvalidRedeemCode, got %v", err)
	}

	// CheckActive succeeds.
	active, err := svc.CheckActive(ctx, u.ID)
	if err != nil || active == nil || !active.ExpiresAt.Equal(want1) {
		t.Fatalf("CheckActive = (%+v, %v)", active, err)
	}

	// GrantAdmin extends active entitlement by 90d -> total 120d from now.
	ent2, err := svc.GrantAdmin(ctx, u.ID, "plan_90d", 90)
	if err != nil {
		t.Fatalf("GrantAdmin: %v", err)
	}
	want2 := now.Add(120 * 24 * time.Hour)
	if !ent2.ExpiresAt.Equal(want2) {
		t.Fatalf("ent2.ExpiresAt = %v, want %v", ent2.ExpiresAt, want2)
	}

	// Advance past expiry -> ErrEntitlementExpired.
	now = want2.Add(time.Second)
	if _, err := svc.CheckActive(ctx, u.ID); !errors.Is(err, ErrEntitlementExpired) {
		t.Fatalf("after expiry expected ErrEntitlementExpired, got %v", err)
	}

	// Model allowlist checks.
	if err := svc.CheckModel("deepseek-chat"); err != nil {
		t.Fatalf("deepseek-chat should be allowed: %v", err)
	}
	if err := svc.CheckModel("mock-ok"); err != nil {
		t.Fatalf("mock-ok should be allowed: %v", err)
	}
	if err := svc.CheckModel("gpt-5-unlimited"); !errors.Is(err, ErrModelNotAllowed) {
		t.Fatalf("gpt-5-unlimited expected ErrModelNotAllowed, got %v", err)
	}
}

func TestEntitlementOptionalWhenNotRequired(t *testing.T) {
	st := pg.NewMemoryStore()
	u, _ := st.CreateUser(context.Background(), "dev@ynau.edu.cn", "phc")
	svc := NewService(st, ServiceConfig{Required: false})

	ent, err := svc.CheckActive(context.Background(), u.ID)
	if err != nil || ent != nil {
		t.Fatalf("expected (nil, nil) when Required=false, got (%+v, %v)", ent, err)
	}
}
