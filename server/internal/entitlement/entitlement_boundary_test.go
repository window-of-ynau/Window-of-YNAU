package entitlement

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"testing"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/config"
	"github.com/window-of-ynau/yunong/server/internal/pg"
)

func TestExactExpiryBoundary(t *testing.T) {
	ctx := context.Background()
	st := pg.NewMemoryStore()
	now := time.Date(2026, 10, 1, 0, 0, 0, 0, time.UTC)
	st.SetClock(func() time.Time { return now })

	u, err := st.CreateUser(ctx, "expiry@ynau.edu.cn", "phc")
	if err != nil {
		t.Fatalf("CreateUser: %v", err)
	}

	svc := NewService(st, ServiceConfig{
		Required: true,
		Now:      func() time.Time { return now },
	})

	ent, err := svc.GrantAdmin(ctx, u.ID, "plan_1d", 1)
	if err != nil {
		t.Fatalf("GrantAdmin: %v", err)
	}

	// 1 nanosecond before expiry -> still active.
	now = ent.ExpiresAt.Add(-time.Nanosecond)
	got, err := svc.CheckActive(ctx, u.ID)
	if err != nil || got == nil {
		t.Fatalf("expected active 1ns before expiry, got (%+v, %v)", got, err)
	}

	// Exact boundary now == expires_at -> expired!
	now = ent.ExpiresAt
	if _, err := svc.CheckActive(ctx, u.ID); !errors.Is(err, ErrEntitlementExpired) {
		t.Fatalf("at exact now == expires_at expected ErrEntitlementExpired, got %v", err)
	}

	// Empty / whitespace userID handling for Required=true vs Required=false.
	if _, err := svc.CheckActive(ctx, "   "); !errors.Is(err, ErrEntitlementExpired) {
		t.Fatalf("empty userID with Required=true expected ErrEntitlementExpired, got %v", err)
	}
	optSvc := NewService(st, ServiceConfig{Required: false, Now: func() time.Time { return now }})
	if got, err := optSvc.CheckActive(ctx, "   "); err != nil || got != nil {
		t.Fatalf("empty userID with Required=false expected (nil, nil), got (%+v, %v)", got, err)
	}
	if got, err := optSvc.CheckActive(ctx, u.ID); err != nil || got != nil {
		t.Fatalf("expired user with Required=false expected (nil, nil), got (%+v, %v)", got, err)
	}
}

func TestGrantAdminValidationAndExtension(t *testing.T) {
	ctx := context.Background()
	st := pg.NewMemoryStore()
	now := time.Date(2026, 10, 1, 0, 0, 0, 0, time.UTC)
	st.SetClock(func() time.Time { return now })

	u, err := st.CreateUser(ctx, "grant@ynau.edu.cn", "phc")
	if err != nil {
		t.Fatalf("CreateUser: %v", err)
	}
	svc := NewService(st, ServiceConfig{Required: true, Now: func() time.Time { return now }})

	for _, tc := range []struct {
		name     string
		userID   string
		planCode string
		days     int
	}{
		{"empty user", "", "plan_30d", 30},
		{"whitespace user", "   ", "plan_30d", 30},
		{"empty plan", u.ID, "", 30},
		{"zero days", u.ID, "plan_30d", 0},
		{"negative days", u.ID, "plan_30d", -5},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := svc.GrantAdmin(ctx, tc.userID, tc.planCode, tc.days); err == nil {
				t.Fatalf("expected error for invalid GrantAdmin args (%+v)", tc)
			}
		})
	}

	if _, err := svc.GrantAdmin(ctx, "nonexistent-user-id", "plan_30d", 30); !errors.Is(err, pg.ErrNotFound) {
		t.Fatalf("unknown user GrantAdmin expected pg.ErrNotFound, got %v", err)
	}

	// First grant -> expires now + 10d.
	e1, err := svc.GrantAdmin(ctx, u.ID, "plan_10d", 10)
	if err != nil {
		t.Fatalf("GrantAdmin 1: %v", err)
	}
	if e1.Source != "admin" || !e1.ExpiresAt.Equal(now.Add(10*24*time.Hour)) {
		t.Fatalf("unexpected first grant: %+v", e1)
	}

	// Advance past expiry; new grant starts from new now, not old expired timestamp.
	now = e1.ExpiresAt.Add(48 * time.Hour)
	e2, err := svc.GrantAdmin(ctx, u.ID, "plan_5d", 5)
	if err != nil {
		t.Fatalf("GrantAdmin 2: %v", err)
	}
	want2 := now.Add(5 * 24 * time.Hour)
	if !e2.ExpiresAt.Equal(want2) {
		t.Fatalf("post-expiry grant ExpiresAt = %v, want %v", e2.ExpiresAt, want2)
	}
}

func TestConcurrentRedeemRaceSingleCode(t *testing.T) {
	ctx := context.Background()
	st := pg.NewMemoryStore()
	now := time.Date(2026, 10, 1, 0, 0, 0, 0, time.UTC)
	st.SetClock(func() time.Time { return now })

	svc := NewService(st, ServiceConfig{Required: true, Now: func() time.Time { return now }})

	const racers = 16
	userIDs := make([]string, racers)
	for i := 0; i < racers; i++ {
		u, err := st.CreateUser(ctx, fmt.Sprintf("racer-%d@ynau.edu.cn", i), "phc")
		if err != nil {
			t.Fatalf("CreateUser %d: %v", i, err)
		}
		userIDs[i] = u.ID
	}

	code := "YN-RACE-0001-AAAA"
	if err := st.InsertRedeemCode(ctx, code, sha256Hex(code), "plan_30d", 30, "race", "admin", nil); err != nil {
		t.Fatalf("InsertRedeemCode: %v", err)
	}

	start := make(chan struct{})
	var wg sync.WaitGroup
	errs := make([]error, racers)
	for i := 0; i < racers; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			<-start
			_, errs[idx] = svc.Redeem(ctx, userIDs[idx], code)
		}(i)
	}
	close(start)
	wg.Wait()

	var okCount, invalidCount int
	for i, err := range errs {
		switch {
		case err == nil:
			okCount++
		case errors.Is(err, ErrInvalidRedeemCode):
			invalidCount++
		default:
			t.Fatalf("unexpected error from racer %d: %v", i, err)
		}
	}
	if okCount != 1 || invalidCount != racers-1 {
		t.Fatalf("concurrent redeem got ok=%d invalid=%d, want 1 and %d", okCount, invalidCount, racers-1)
	}
}

func TestRedeemInvalidExpiredRevokedAndDisabledUser(t *testing.T) {
	ctx := context.Background()
	st := pg.NewMemoryStore()
	now := time.Date(2026, 10, 1, 0, 0, 0, 0, time.UTC)
	st.SetClock(func() time.Time { return now })

	u, err := st.CreateUser(ctx, "redeemer@ynau.edu.cn", "phc")
	if err != nil {
		t.Fatalf("CreateUser: %v", err)
	}
	svc := NewService(st, ServiceConfig{Required: true, Now: func() time.Time { return now }})

	// Empty inputs -> ErrInvalidRedeemCode.
	if _, err := svc.Redeem(ctx, "", "CODE"); !errors.Is(err, ErrInvalidRedeemCode) {
		t.Fatalf("empty userID expected ErrInvalidRedeemCode, got %v", err)
	}
	if _, err := svc.Redeem(ctx, u.ID, "   "); !errors.Is(err, ErrInvalidRedeemCode) {
		t.Fatalf("blank code expected ErrInvalidRedeemCode, got %v", err)
	}

	// Code at exact expiry (now == expiresAt) -> ErrInvalidRedeemCode.
	expAt := now
	expCode := "YN-EXP-EXACT"
	if err := st.InsertRedeemCode(ctx, expCode, sha256Hex(expCode), "plan_30d", 30, "b", "admin", &expAt); err != nil {
		t.Fatalf("InsertRedeemCode expired: %v", err)
	}
	if _, err := svc.Redeem(ctx, u.ID, expCode); !errors.Is(err, ErrInvalidRedeemCode) {
		t.Fatalf("exact expiry redeem code expected ErrInvalidRedeemCode, got %v", err)
	}

	// Revoked code -> ErrInvalidRedeemCode.
	revCode := "YN-REVOKED-1"
	if err := st.InsertRedeemCode(ctx, revCode, sha256Hex(revCode), "plan_30d", 30, "b", "admin", nil); err != nil {
		t.Fatalf("InsertRedeemCode revoked: %v", err)
	}
	st.RevokeRedeemCode(revCode)
	if _, err := svc.Redeem(ctx, u.ID, revCode); !errors.Is(err, ErrInvalidRedeemCode) {
		t.Fatalf("revoked redeem code expected ErrInvalidRedeemCode, got %v", err)
	}

	// Disabled user -> pg.ErrUserDisabled even with valid code.
	goodCode := "YN-GOOD-FOR-DISABLED"
	if err := st.InsertRedeemCode(ctx, goodCode, sha256Hex(goodCode), "plan_30d", 30, "b", "admin", nil); err != nil {
		t.Fatalf("InsertRedeemCode good: %v", err)
	}
	if err := st.DisableUser(ctx, u.ID); err != nil {
		t.Fatalf("DisableUser: %v", err)
	}
	if _, err := svc.Redeem(ctx, u.ID, goodCode); !errors.Is(err, pg.ErrUserDisabled) {
		t.Fatalf("disabled user redeem expected pg.ErrUserDisabled, got %v", err)
	}
}

func TestAllowedModelsDefensiveCopyAndAllowAny(t *testing.T) {
	appCfg := config.Config{
		EntitlementRequired: true,
		AllowedModels:       []string{"deepseek-chat"},
		AllowAnyModel:       false,
	}
	svc := NewService(pg.NewMemoryStore(), ServiceConfigFromApp(appCfg))
	appCfg.AllowedModels[0] = "mutated-externally"

	models := svc.AllowedModels()
	if len(models) != 1 || models[0] != "deepseek-chat" {
		t.Fatalf("AllowedModels = %v, want [deepseek-chat]", models)
	}
	models[0] = "mutated-again"
	if err := svc.CheckModel("deepseek-chat"); err != nil {
		t.Fatalf("mutating returned slice broke CheckModel: %v", err)
	}

	anySvc := NewService(pg.NewMemoryStore(), ServiceConfig{AllowAnyModel: true})
	if !anySvc.IsModelAllowed("arbitrary-model") {
		t.Fatal("AllowAnyModel=true should allow arbitrary model")
	}
}
