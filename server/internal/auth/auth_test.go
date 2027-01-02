package auth

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/pg"
)

func fastHasher(t *testing.T, maxParallel int) *PasswordHasher {
	t.Helper()
	h, err := NewPasswordHasher(Argon2Params{
		MemoryKiB:   8 * 1024,
		Time:        1,
		Threads:     1,
		SaltLen:     16,
		KeyLen:      32,
		MaxParallel: maxParallel,
	})
	if err != nil {
		t.Fatalf("NewPasswordHasher: %v", err)
	}
	return h
}

func TestNormalizeEmail(t *testing.T) {
	cases := []struct {
		in      string
		want    string
		wantErr bool
	}{
		{"  Alice@Example.COM ", "alice@example.com", false},
		{"alice+tag1@example.com", "alice@example.com", false},
		{"Alice+foo+bar@YNAU.EDU.CN", "alice@ynau.edu.cn", false},
		{"user.name+promo@sub.domain.org", "user.name@sub.domain.org", false},
		{"+onlytag@example.com", "", true},
		{"bad", "", true},
		{"a@b@c.com", "", true},
		{"user@localhost", "", true},
		{"user@.example.com", "", true},
		{".user@example.com", "", true},
		{"us..er@example.com", "", true},
		{"user name@example.com", "", true},
		{"", "", true},
	}

	for _, tc := range cases {
		got, err := NormalizeEmail(tc.in)
		if tc.wantErr {
			if !errors.Is(err, ErrInvalidEmail) {
				t.Errorf("NormalizeEmail(%q): got err=%v, want ErrInvalidEmail", tc.in, err)
			}
			continue
		}
		if err != nil || got != tc.want {
			t.Errorf("NormalizeEmail(%q) = (%q, %v), want (%q, nil)", tc.in, got, err, tc.want)
		}
	}
}

func TestPasswordHasherPHCAndSemaphore(t *testing.T) {
	h := fastHasher(t, 1)
	ctx := context.Background()

	phc, err := h.Hash(ctx, "CorrectHorseBatteryStaple!")
	if err != nil {
		t.Fatalf("Hash: %v", err)
	}
	if !strings.HasPrefix(phc, "$argon2id$v=19$") {
		t.Fatalf("unexpected PHC prefix: %q", phc)
	}
	ok, err := h.Verify(ctx, "CorrectHorseBatteryStaple!", phc)
	if err != nil || !ok {
		t.Fatalf("Verify valid password = (%v, %v), want (true, nil)", ok, err)
	}
	ok, err = h.Verify(ctx, "WrongPassword!", phc)
	if err != nil || ok {
		t.Fatalf("Verify wrong password = (%v, %v), want (false, nil)", ok, err)
	}

	// Malformed or oversized PHC rejected cleanly.
	if _, err := h.Verify(ctx, "pw", "$argon2id$v=19$m=999999999,t=2,p=1$AAAAAAAAAAAAAAAAAAAAAA$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"); err == nil {
		t.Fatalf("expected oversized memory PHC to be rejected")
	}

	// Semaphore cancellation when slot is occupied.
	h.sem <- struct{}{}
	defer func() { <-h.sem }()

	cctx, cancel := context.WithTimeout(ctx, 20*time.Millisecond)
	defer cancel()
	if _, err := h.Hash(cctx, "blocked-password"); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected context.DeadlineExceeded when semaphore full, got %v", err)
	}
}

func TestServiceRegisterLoginRefreshLogoutLifecycle(t *testing.T) {
	ctx := context.Background()
	st := pg.NewMemoryStore()
	now := time.Date(2026, 7, 1, 10, 0, 0, 0, time.UTC)
	st.SetClock(func() time.Time { return now })

	svc := NewService(st, fastHasher(t, 4), ServiceConfig{
		InviteRequired:  true,
		AccessTokenTTL:  time.Hour,
		RefreshTokenTTL: 24 * time.Hour,
		Now:             func() time.Time { return now },
	})

	// Missing invite -> ErrInvalidInvite
	if _, err := svc.Register(ctx, RegisterRequest{
		Email:    "student+tag@ynau.edu.cn",
		Password: "Password123!",
	}); !errors.Is(err, ErrInvalidInvite) {
		t.Fatalf("missing invite expected ErrInvalidInvite, got %v", err)
	}

	// Unknown invite -> same ErrInvalidInvite
	if _, err := svc.Register(ctx, RegisterRequest{
		Email:      "student+tag@ynau.edu.cn",
		Password:   "Password123!",
		InviteCode: "nonexistent",
	}); !errors.Is(err, ErrInvalidInvite) {
		t.Fatalf("unknown invite expected ErrInvalidInvite, got %v", err)
	}

	// Insert valid invite code hash.
	inviteRaw := "YNAU-2026-ALPHA"
	exp := now.Add(time.Hour)
	if err := st.InsertInviteCode(ctx, HashToken(inviteRaw), "fall26", "admin", &exp, 1, ""); err != nil {
		t.Fatalf("InsertInviteCode: %v", err)
	}

	reg, err := svc.Register(ctx, RegisterRequest{
		Email:      "Student+signup@YNAU.edu.cn",
		Password:   "Password123!",
		InviteCode: inviteRaw,
		ClientIP:   "203.0.113.10",
		UserAgent:  "YunongApp/2.0",
	})
	if err != nil {
		t.Fatalf("Register: %v", err)
	}
	if reg.User.Email != "student@ynau.edu.cn" {
		t.Fatalf("normalized email = %q, want student@ynau.edu.cn", reg.User.Email)
	}
	if reg.AccessToken == "" || reg.RefreshToken == "" {
		t.Fatalf("expected non-empty token pair")
	}

	// Verify IP/UA stored as hashes only (never plaintext).
	reds := st.InviteRedemptions()
	if len(reds) != 1 || reds[0].IPHash != HashToken("203.0.113.10") || reds[0].UAHash != HashToken("YunongApp/2.0") {
		t.Fatalf("unexpected invite redemption hashes: %+v", reds)
	}

	// Authenticate with Bearer prefix.
	sess, err := svc.Authenticate(ctx, "Bearer "+reg.AccessToken)
	if err != nil || sess.UserID != reg.User.ID {
		t.Fatalf("Authenticate failed: (%+v, %v)", sess, err)
	}

	// Login with different "+tag" resolves to same normalized account.
	loginRes, err := svc.Login(ctx, "student+mobile@ynau.edu.cn", "Password123!")
	if err != nil || loginRes.User.ID != reg.User.ID {
		t.Fatalf("Login with +tag failed: (%+v, %v)", loginRes, err)
	}

	// Unknown email & wrong password both return ErrInvalidCredentials.
	if _, err := svc.Login(ctx, "nobody@ynau.edu.cn", "Password123!"); !errors.Is(err, ErrInvalidCredentials) {
		t.Fatalf("unknown email expected ErrInvalidCredentials, got %v", err)
	}
	if _, err := svc.Login(ctx, "student@ynau.edu.cn", "WrongPassword!"); !errors.Is(err, ErrInvalidCredentials) {
		t.Fatalf("wrong password expected ErrInvalidCredentials, got %v", err)
	}

	// Refresh rotation & reuse detection.
	rot, err := svc.Refresh(ctx, loginRes.RefreshToken)
	if err != nil {
		t.Fatalf("Refresh: %v", err)
	}
	if _, err := svc.Authenticate(ctx, rot.AccessToken); err != nil {
		t.Fatalf("rotated access token should be valid: %v", err)
	}

	// Replaying old refresh token triggers family revocation!
	if _, err := svc.Refresh(ctx, loginRes.RefreshToken); !errors.Is(err, ErrTokenReused) {
		t.Fatalf("replayed refresh token expected ErrTokenReused, got %v", err)
	}
	if _, err := svc.Authenticate(ctx, rot.AccessToken); !errors.Is(err, ErrUnauthorized) {
		t.Fatalf("rotated access token must be revoked on reuse, got %v", err)
	}

	// Logout revokes current token.
	login2, err := svc.Login(ctx, "student@ynau.edu.cn", "Password123!")
	if err != nil {
		t.Fatalf("second Login: %v", err)
	}
	if err := svc.Logout(ctx, "Bearer "+login2.AccessToken); err != nil {
		t.Fatalf("Logout: %v", err)
	}
	if _, err := svc.Authenticate(ctx, login2.AccessToken); !errors.Is(err, ErrUnauthorized) {
		t.Fatalf("logged-out token expected ErrUnauthorized, got %v", err)
	}

	// Disabling user blocks login and revokes tokens.
	login3, _ := svc.Login(ctx, "student@ynau.edu.cn", "Password123!")
	if err := st.DisableUser(ctx, reg.User.ID); err != nil {
		t.Fatalf("DisableUser: %v", err)
	}
	if _, err := svc.Authenticate(ctx, login3.AccessToken); !errors.Is(err, ErrUserDisabled) {
		t.Fatalf("disabled user token expected ErrUserDisabled, got %v", err)
	}
	if _, err := svc.Login(ctx, "student@ynau.edu.cn", "Password123!"); !errors.Is(err, ErrUserDisabled) {
		t.Fatalf("disabled user login expected ErrUserDisabled, got %v", err)
	}
}
