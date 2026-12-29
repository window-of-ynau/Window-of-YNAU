package auth

import (
	"context"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/pg"
)

func TestExtractBearerToken(t *testing.T) {
	cases := []struct {
		header  string
		wantTok string
		wantOK  bool
	}{
		{"Bearer abc123", "abc123", true},
		{"bearer abc123", "abc123", true},
		{"  BeArEr   tok_xyz-99  ", "tok_xyz-99", true},
		{"", "", false},
		{"   ", "", false},
		{"Bearer", "", false},
		{"Bearer ", "", false},
		{"Bearer   ", "", false},
		{"Basic abc123", "", false},
		{"Bearerx abc123", "", false},
		{"Bearer two tokens", "", false},
		{"Bearer tok\ten", "", false},
		{"Bearer tok\nen", "", false},
		{"Bearer tok\ren", "", false},
	}

	for _, tc := range cases {
		got, ok := ExtractBearerToken(tc.header)
		if ok != tc.wantOK || got != tc.wantTok {
			t.Errorf("ExtractBearerToken(%q) = (%q, %v), want (%q, %v)", tc.header, got, ok, tc.wantTok, tc.wantOK)
		}
	}
}

func TestDefaultArgon2ParamsAndHasherClamping(t *testing.T) {
	def := DefaultArgon2Params()
	if def.MemoryKiB != 19*1024 || def.Time != 2 || def.Threads != 1 || def.SaltLen != 16 || def.KeyLen != 32 || def.MaxParallel != 4 {
		t.Fatalf("unexpected DefaultArgon2Params: %+v", def)
	}

	// Zero-value params clamp to safe defaults.
	h, err := NewPasswordHasher(Argon2Params{})
	if err != nil {
		t.Fatalf("NewPasswordHasher(zero): %v", err)
	}
	if h.params.MemoryKiB != 19*1024 || h.params.Time != 2 || h.params.Threads != 1 || h.params.SaltLen != 16 || h.params.KeyLen != 32 || h.params.MaxParallel != 4 {
		t.Fatalf("zero-param clamping unexpected: %+v", h.params)
	}
}

func TestParsePHCRejections(t *testing.T) {
	h := fastHasher(t, 2)
	ctx := context.Background()

	badHashes := []string{
		"",
		"not-phc",
		"$argon2i$v=19$m=8192,t=1,p=1$AAAAAAAAAAAAAAAAAAAAAA$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
		"$argon2id$v=18$m=8192,t=1,p=1$AAAAAAAAAAAAAAAAAAAAAA$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
		"$argon2id$v=19$badkv$AAAAAAAAAAAAAAAAAAAAAA$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
		"$argon2id$v=19$m=abc,t=1,p=1$AAAAAAAAAAAAAAAAAAAAAA$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
		"$argon2id$v=19$m=8192,t=1,p=256$AAAAAAAAAAAAAAAAAAAAAA$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
		"$argon2id$v=19$m=8192,t=1,p=1,x=1$AAAAAAAAAAAAAAAAAAAAAA$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
		"$argon2id$v=19$m=8192,t=1$AAAAAAAAAAAAAAAAAAAAAA$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
		"$argon2id$v=19$m=0,t=1,p=1$AAAAAAAAAAAAAAAAAAAAAA$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
		"$argon2id$v=19$m=8192,t=11,p=1$AAAAAAAAAAAAAAAAAAAAAA$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
		"$argon2id$v=19$m=8192,t=1,p=9$AAAAAAAAAAAAAAAAAAAAAA$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
		"$argon2id$v=19$m=8192,t=1,p=1$short$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
		"$argon2id$v=19$m=8192,t=1,p=1$AAAAAAAAAAAAAAAAAAAAAA$short",
	}
	for _, encoded := range badHashes {
		if ok, err := h.Verify(ctx, "password123", encoded); err == nil || ok {
			t.Errorf("Verify(%q) = (%v, %v), want error", encoded, ok, err)
		}
	}
}

func TestNormalizeEmail_PlusTagAndBoundaries(t *testing.T) {
	maxLocal64 := strings.Repeat("a", 64)
	overLocal65 := strings.Repeat("a", 65)
	// Build a valid 254-char email: 64 + '@' + 63 + '.' + 63 + '.' + 62 = 254
	domain189 := strings.Repeat("b", 63) + "." + strings.Repeat("c", 63) + "." + strings.Repeat("d", 61)
	max254 := maxLocal64 + "@" + domain189
	over255 := maxLocal64 + "@" + domain189 + "e"

	cases := []struct {
		in      string
		want    string
		wantErr bool
	}{
		{"user+@example.com", "user@example.com", false},
		{"user+tag+extra@example.com", "user@example.com", false},
		{"user.+tag@example.com", "", true}, // stripping +tag leaves trailing dot in local
		{"+tag@example.com", "", true},
		{maxLocal64 + "+tag@example.com", "", true}, // pre-strip local exceeds 64 bytes
		{maxLocal64 + "@example.com", maxLocal64 + "@example.com", false},
		{overLocal65 + "@example.com", "", true},
		{max254, max254, false},
		{over255, "", true},
		{"user@example.c", "", true},
		{"user@-example.com", "", true},
		{"user@example-.com", "", true},
		{"user@a..b.com", "", true},
		{"user@example.com.", "", true},
		{"user@ex_ample.com", "", true},
		{"user@" + strings.Repeat("x", 64) + ".com", "", true},
	}

	for _, tc := range cases {
		got, err := NormalizeEmail(tc.in)
		if tc.wantErr {
			if !errors.Is(err, ErrInvalidEmail) {
				t.Errorf("NormalizeEmail(%q) err = %v, want ErrInvalidEmail", tc.in, err)
			}
			continue
		}
		if err != nil || got != tc.want {
			t.Errorf("NormalizeEmail(%q) = (%q, %v), want (%q, nil)", tc.in, got, err, tc.want)
		}
	}
}

func TestPasswordLengthBoundaries(t *testing.T) {
	ctx := context.Background()
	st := pg.NewMemoryStore()
	svc := NewService(st, fastHasher(t, 4), ServiceConfig{InviteRequired: false})

	pw7 := strings.Repeat("a", 7)
	pw8 := strings.Repeat("b", 8)
	pw128 := strings.Repeat("c", 128)
	pw129 := strings.Repeat("d", 129)

	if !errors.Is(ValidatePassword(pw7), ErrWeakPassword) {
		t.Fatal("7-byte password should fail ValidatePassword")
	}
	if err := ValidatePassword(pw8); err != nil {
		t.Fatalf("8-byte password failed ValidatePassword: %v", err)
	}
	if err := ValidatePassword(pw128); err != nil {
		t.Fatalf("128-byte password failed ValidatePassword: %v", err)
	}
	if !errors.Is(ValidatePassword(pw129), ErrWeakPassword) {
		t.Fatal("129-byte password should fail ValidatePassword")
	}

	if _, err := svc.Register(ctx, RegisterRequest{Email: "short@ynau.edu.cn", Password: pw7}); !errors.Is(err, ErrWeakPassword) {
		t.Fatalf("7-byte password Register err = %v, want ErrWeakPassword", err)
	}
	if _, err := svc.Register(ctx, RegisterRequest{Email: "long@ynau.edu.cn", Password: pw129}); !errors.Is(err, ErrWeakPassword) {
		t.Fatalf("129-byte password Register err = %v, want ErrWeakPassword", err)
	}

	res8, err := svc.Register(ctx, RegisterRequest{Email: "min8@ynau.edu.cn", Password: pw8})
	if err != nil || res8.User.Email != "min8@ynau.edu.cn" {
		t.Fatalf("8-byte password Register failed: %v", err)
	}
	// Duplicate email without invite mode -> ErrEmailExists
	if _, err := svc.Register(ctx, RegisterRequest{Email: "min8+dup@ynau.edu.cn", Password: pw8}); !errors.Is(err, ErrEmailExists) {
		t.Fatalf("duplicate Register err = %v, want ErrEmailExists", err)
	}

	if _, err := svc.Register(ctx, RegisterRequest{Email: "max128@ynau.edu.cn", Password: pw128}); err != nil {
		t.Fatalf("128-byte password Register failed: %v", err)
	}
	if _, err := svc.Login(ctx, "max128@ynau.edu.cn", pw128); err != nil {
		t.Fatalf("128-byte password Login failed: %v", err)
	}
	if _, err := svc.Login(ctx, "max128@ynau.edu.cn", pw129); !errors.Is(err, ErrInvalidCredentials) {
		t.Fatalf("129-byte password Login err = %v, want ErrInvalidCredentials", err)
	}
	if _, err := svc.Login(ctx, "max128@ynau.edu.cn", ""); !errors.Is(err, ErrInvalidCredentials) {
		t.Fatalf("empty password Login err = %v, want ErrInvalidCredentials", err)
	}
}

func TestLogoutAllAndDisabledUserRefreshAndExpiry(t *testing.T) {
	ctx := context.Background()
	st := pg.NewMemoryStore()
	now := time.Date(2026, 9, 1, 12, 0, 0, 0, time.UTC)
	st.SetClock(func() time.Time { return now })

	svc := NewService(st, fastHasher(t, 4), ServiceConfig{
		InviteRequired:  false,
		AccessTokenTTL:  time.Hour,
		RefreshTokenTTL: 24 * time.Hour,
		Now:             func() time.Time { return now },
	})

	reg, err := svc.Register(ctx, RegisterRequest{Email: "multi@ynau.edu.cn", Password: "Password123!"})
	if err != nil {
		t.Fatalf("Register: %v", err)
	}
	login2, err := svc.Login(ctx, "multi@ynau.edu.cn", "Password123!")
	if err != nil {
		t.Fatalf("Login 2: %v", err)
	}

	// LogoutAll revokes all access and refresh tokens for the user.
	if err := svc.LogoutAll(ctx, reg.User.ID); err != nil {
		t.Fatalf("LogoutAll: %v", err)
	}
	if _, err := svc.Authenticate(ctx, reg.AccessToken); !errors.Is(err, ErrUnauthorized) {
		t.Fatalf("session 1 access expected ErrUnauthorized, got %v", err)
	}
	if _, err := svc.Authenticate(ctx, login2.AccessToken); !errors.Is(err, ErrUnauthorized) {
		t.Fatalf("session 2 access expected ErrUnauthorized, got %v", err)
	}
	if _, err := svc.Refresh(ctx, reg.RefreshToken); !errors.Is(err, ErrTokenReused) {
		t.Fatalf("revoked refresh 1 expected ErrTokenReused, got %v", err)
	}

	// Empty/invalid token handling.
	if err := svc.Logout(ctx, "   "); !errors.Is(err, ErrUnauthorized) {
		t.Fatalf("empty Logout expected ErrUnauthorized, got %v", err)
	}
	if _, err := svc.Refresh(ctx, "   "); !errors.Is(err, ErrUnauthorized) {
		t.Fatalf("empty Refresh expected ErrUnauthorized, got %v", err)
	}
	if _, err := svc.Refresh(ctx, "unknown-refresh-token"); !errors.Is(err, ErrUnauthorized) {
		t.Fatalf("unknown Refresh expected ErrUnauthorized, got %v", err)
	}
	if _, err := svc.Authenticate(ctx, "Bearer a b"); !errors.Is(err, ErrUnauthorized) {
		t.Fatalf("malformed Bearer Authenticate expected ErrUnauthorized, got %v", err)
	}

	// Expiry boundary: exact TTL boundary is expired (!ExpiresAt.After(now)).
	login3, err := svc.Login(ctx, "multi@ynau.edu.cn", "Password123!")
	if err != nil {
		t.Fatalf("Login 3: %v", err)
	}
	now = login3.AccessExpiresAt
	if _, err := svc.Authenticate(ctx, login3.AccessToken); !errors.Is(err, ErrTokenExpired) {
		t.Fatalf("access token at exact expiry expected ErrTokenExpired, got %v", err)
	}
	now = login3.RefreshExpiresAt
	if _, err := svc.Refresh(ctx, login3.RefreshToken); !errors.Is(err, ErrTokenExpired) {
		t.Fatalf("refresh token at exact expiry expected ErrTokenExpired, got %v", err)
	}

	// Disabled user refresh rejection.
	now = time.Date(2026, 9, 1, 12, 0, 0, 0, time.UTC)
	login4, err := svc.Login(ctx, "multi@ynau.edu.cn", "Password123!")
	if err != nil {
		t.Fatalf("Login 4: %v", err)
	}
	if err := st.DisableUser(ctx, reg.User.ID); err != nil {
		t.Fatalf("DisableUser: %v", err)
	}
	if _, err := svc.Refresh(ctx, login4.RefreshToken); !errors.Is(err, ErrUserDisabled) && !errors.Is(err, ErrTokenReused) {
		t.Fatalf("disabled user Refresh expected ErrUserDisabled or ErrTokenReused, got %v", err)
	}
}

func TestConcurrentRefreshRotationAndFamilyRevocation(t *testing.T) {
	ctx := context.Background()
	st := pg.NewMemoryStore()
	svc := NewService(st, fastHasher(t, 4), ServiceConfig{
		InviteRequired:  false,
		AccessTokenTTL:  time.Hour,
		RefreshTokenTTL: 24 * time.Hour,
	})

	reg, err := svc.Register(ctx, RegisterRequest{Email: "race@ynau.edu.cn", Password: "Password123!"})
	if err != nil {
		t.Fatalf("Register: %v", err)
	}

	const racers = 12
	start := make(chan struct{})
	var wg sync.WaitGroup
	results := make([]AuthResult, racers)
	errs := make([]error, racers)

	for i := 0; i < racers; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			<-start
			results[idx], errs[idx] = svc.Refresh(ctx, reg.RefreshToken)
		}(i)
	}
	close(start)
	wg.Wait()

	var successes int
	var winnerIdx int
	var reused int
	for i := 0; i < racers; i++ {
		switch {
		case errs[i] == nil:
			successes++
			winnerIdx = i
		case errors.Is(errs[i], ErrTokenReused):
			reused++
		default:
			t.Fatalf("unexpected error from concurrent Refresh[%d]: %v", i, errs[i])
		}
	}
	if successes != 1 || reused != racers-1 {
		t.Fatalf("concurrent refresh got successes=%d reused=%d, want 1 and %d", successes, reused, racers-1)
	}

	// Because the losing racers replayed the consumed refresh token, the winner's
	// newly issued access and refresh tokens must also be family-revoked.
	if _, err := svc.Authenticate(ctx, results[winnerIdx].AccessToken); !errors.Is(err, ErrUnauthorized) {
		t.Fatalf("winner access token expected ErrUnauthorized after reuse revocation, got %v", err)
	}
	if _, err := svc.Refresh(ctx, results[winnerIdx].RefreshToken); !errors.Is(err, ErrTokenReused) {
		t.Fatalf("winner refresh token expected ErrTokenReused after reuse revocation, got %v", err)
	}
}
