package httpapi_test

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/auth"
	"github.com/window-of-ynau/yunong/server/internal/config"
	"github.com/window-of-ynau/yunong/server/internal/httpapi"
	"github.com/window-of-ynau/yunong/server/internal/kb"
	"github.com/window-of-ynau/yunong/server/internal/pg"
)

func randomTag() string {
	var b [6]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

func TestPGIntegrationEndToEnd(t *testing.T) {
	dbURL := strings.TrimSpace(os.Getenv("DATABASE_URL"))
	if dbURL == "" {
		if os.Getenv("YUNONG_PG_TESTS_REQUIRED") == "1" {
			t.Fatal("YUNONG_PG_TESTS_REQUIRED=1 but DATABASE_URL is unset")
		}
		t.Skip("DATABASE_URL not set; skipping real PostgreSQL integration test")
	}

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	// 1. Connect + Ping + CheckSchema (verifies 0001..0010 migrations applied)
	store, err := pg.NewPGStore(ctx, dbURL)
	if err != nil {
		t.Fatalf("pg.NewPGStore (Ping + CheckSchema) failed: %v", err)
	}
	defer store.Close()

	mockUp := startMockUpstream(t)
	defer mockUp.Close()

	kek := bytes.Repeat([]byte{0x7a}, 32)
	_, priv, err := kb.GenerateSigningKeyPair()
	if err != nil {
		t.Fatalf("GenerateSigningKeyPair: %v", err)
	}

	tag := randomTag()
	cfg := config.Config{
		BindAddr:                  "127.0.0.1:0",
		DatabaseURL:               dbURL,
		Version:                   "2.0.0-pg-test",
		InviteRequired:            true,
		EntitlementRequired:       true,
		AllowedModels:             []string{"mock-*"},
		ConcurrencyLimit:          20,
		ConcurrencyQueueMS:        2000,
		MaxInputTokens:            32000,
		UpstreamBaseURL:           mockUp.URL,
		UpstreamAPIKey:            "sk-pg-test",
		AllowPrivateUpstream:      true,
		UpstreamConnectTimeout:    5 * time.Second,
		UpstreamFirstEventTimeout: 5 * time.Second,
		UpstreamIdleTimeout:       5 * time.Second,
		SSEHeartbeatInterval:      2 * time.Second,
		SearchProvider:            "mock",
		SearchUpstreamURL:         mockUp.URL + "/search",
		SearchUpstreamKey:         "search-key",
		UsageSamplePercent:        100,
		SampleSalt:                "4f3a9c1e7b2d8065af19c4e3b7d2508f6a1c9e4d3b7f2058c6a92e1d4b7f3085",
		AdminToken:                "pg-admin-" + tag,
		AccessTokenTTL:            time.Hour,
		RefreshTokenTTL:           24 * time.Hour,
		KBMasterKey:               kek,
		KBMasterKeyHex:            hex.EncodeToString(kek),
		KBSigningPrivKey:          priv,
		KBLeaseTTLHours:           48,
	}

	deps, cleanup, err := httpapi.NewDefaultDependencies(cfg, store, slog.New(slog.NewTextHandler(io.Discard, nil)))
	if err != nil {
		t.Fatalf("NewDefaultDependencies: %v", err)
	}
	defer func() {
		cctx, ccancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer ccancel()
		_ = cleanup(cctx)
	}()

	h := httpapi.NewRouter(deps)
	adminHdr := map[string]string{"Authorization": "Bearer " + cfg.AdminToken}

	// 2. /readyz reports db=ok
	rr, env := doReq(t, h, http.MethodGet, "/readyz", nil, nil)
	if rr.Code != http.StatusOK || env["data"].(map[string]any)["db"] != "ok" {
		t.Fatalf("/readyz against real PG = %d %v", rr.Code, env)
	}

	// 3. Atomic invite consumption race (max_uses=1 across 6 goroutines -> exactly 1 succeeds)
	raceInvite := "ynau-race-" + tag
	exp := time.Now().UTC().Add(time.Hour)
	if err := store.InsertInviteCode(ctx, auth.HashToken(raceInvite), "pg-it-"+tag, "test", &exp, 1, ""); err != nil {
		t.Fatalf("InsertInviteCode: %v", err)
	}
	var wins atomic.Int32
	var wg sync.WaitGroup
	for i := 0; i < 6; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			email := fmt.Sprintf("pg-race-%s-%d@example.com", tag, idx)
			if _, err := store.CreateUserWithInvite(ctx, email, "phc-placeholder", auth.HashToken(raceInvite), "", ""); err == nil {
				wins.Add(1)
			}
		}(i)
	}
	wg.Wait()
	if wins.Load() != 1 {
		t.Fatalf("PG atomic invite race wins = %d, want 1", wins.Load())
	}

	// 4. Register via HTTP -> Login -> Refresh -> Reuse family revocation
	rr, env = doReq(t, h, http.MethodPost, "/internal/admin/invites", map[string]any{"batch": "pg-" + tag, "count": 1}, adminHdr)
	if rr.Code != http.StatusCreated {
		t.Fatalf("admin create invite = %d %v", rr.Code, env)
	}
	invite := env["data"].(map[string]any)["codes"].([]any)[0].(string)

	email := fmt.Sprintf("pg-user-%s@example.com", tag)
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/auth/register", map[string]any{
		"email": email, "password": "Password123!", "invite_code": invite,
	}, nil)
	if rr.Code != http.StatusCreated {
		t.Fatalf("register = %d %v", rr.Code, env)
	}
	regData := env["data"].(map[string]any)
	userID := regData["user_id"].(string)
	origRefresh := regData["refresh_token"].(string)

	rr, env = doReq(t, h, http.MethodPost, "/api/v1/auth/refresh", map[string]any{"refresh_token": origRefresh}, nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("refresh = %d %v", rr.Code, env)
	}
	rotatedAccess := env["data"].(map[string]any)["access_token"].(string)

	// Replay old refresh -> 401 TOKEN_REUSED + revokes rotatedAccess
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/auth/refresh", map[string]any{"refresh_token": origRefresh}, nil)
	if rr.Code != http.StatusUnauthorized || env["error"].(map[string]any)["code"] != "TOKEN_REUSED" {
		t.Fatalf("reuse refresh = %d %v", rr.Code, env)
	}
	rr, _ = doReq(t, h, http.MethodGet, "/api/v1/me", nil, map[string]string{"Authorization": "Bearer " + rotatedAccess})
	if rr.Code != http.StatusUnauthorized {
		t.Fatalf("rotated access after reuse expected 401, got %d", rr.Code)
	}

	// Fresh login for paid & KB flows.
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/auth/login", map[string]any{"email": email, "password": "Password123!"}, nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("login = %d %v", rr.Code, env)
	}
	token := env["data"].(map[string]any)["access_token"].(string)
	bearerHdr := map[string]string{"Authorization": "Bearer " + token}

	// 5. Redeem two 30d codes -> second extends entitlement to ~60d
	rr, env = doReq(t, h, http.MethodPost, "/internal/admin/redeem-codes", map[string]any{
		"plan_code": "plan_30d", "valid_days": 30, "count": 2, "batch": "pg-" + tag,
	}, adminHdr)
	if rr.Code != http.StatusCreated {
		t.Fatalf("admin redeem-codes = %d %v", rr.Code, env)
	}
	rcodes := env["data"].(map[string]any)["codes"].([]any)

	rr, env = doReq(t, h, http.MethodPost, "/api/v1/entitlements/redeem", map[string]any{"code": rcodes[0].(string)}, bearerHdr)
	if rr.Code != http.StatusOK {
		t.Fatalf("redeem 1 = %d %v", rr.Code, env)
	}
	exp1, _ := time.Parse(time.RFC3339, env["data"].(map[string]any)["expires_at"].(string))

	rr, env = doReq(t, h, http.MethodPost, "/api/v1/entitlements/redeem", map[string]any{"code": rcodes[1].(string)}, bearerHdr)
	if rr.Code != http.StatusOK {
		t.Fatalf("redeem 2 = %d %v", rr.Code, env)
	}
	exp2, _ := time.Parse(time.RFC3339, env["data"].(map[string]any)["expires_at"].(string))
	if exp2.Sub(exp1) < 29*24*time.Hour {
		t.Fatalf("expected second redeem to extend by ~30d: exp1=%v exp2=%v", exp1, exp2)
	}

	// 6. Chat stream + usage_samples upsert idempotency on (user_id, turn_id, round)
	turnID := "pg-turn-" + tag
	chatBody := map[string]any{
		"session_id": "pg-sess", "turn_id": turnID, "round": 1,
		"model": "mock-ok", "protocol": "openai_completions",
		"messages": []map[string]any{{"role": "user", "content": "你好"}},
	}
	rr, _ = doReq(t, h, http.MethodPost, "/api/v1/chat/stream", chatBody, bearerHdr)
	if rr.Code != http.StatusOK {
		t.Fatalf("chat stream = %d %s", rr.Code, rr.Body.String())
	}
	// Replay same (user_id, turn_id, round) upsert directly to verify ON CONFLICT DO UPDATE.
	if err := store.UpsertUsageSample(ctx, pg.UsageSample{
		UserID: userID, ReqID: "r-replay", TurnID: turnID, Model: "mock-ok",
		Protocol: "openai_completions", Channel: "plan", Round: 1, TokensIn: 12, TokensOut: 8,
	}); err != nil {
		t.Fatalf("UpsertUsageSample replay: %v", err)
	}

	// 7. KB publish + diff + lease persistence
	packID := "pg-pack-" + tag
	rr, env = doReq(t, h, http.MethodPost, "/internal/admin/packs/"+packID+"/publish", map[string]any{
		"name": "PG Test Pack",
		"entries": []map[string]any{
			{"entry_id": "e1", "category": "rules", "title": "Title 1", "content": "Content 1"},
		},
	}, adminHdr)
	if rr.Code != http.StatusOK {
		t.Fatalf("KB publish = %d %v", rr.Code, env)
	}
	rr, _ = doReq(t, h, http.MethodGet, "/api/v1/kb/packs/"+packID+"/diff?since=0", nil, bearerHdr)
	if rr.Code != http.StatusOK {
		t.Fatalf("KB diff = %d %s", rr.Code, rr.Body.String())
	}
	rr, _ = doReq(t, h, http.MethodPost, "/api/v1/kb/lease", map[string]any{"pack_id": packID}, bearerHdr)
	if rr.Code != http.StatusOK {
		t.Fatalf("KB lease = %d %s", rr.Code, rr.Body.String())
	}

	// 8. Admin disable user -> immediately revokes bearer token
	rr, env = doReq(t, h, http.MethodPost, "/internal/admin/users/"+userID+"/disable", nil, adminHdr)
	if rr.Code != http.StatusOK {
		t.Fatalf("disable user = %d %v", rr.Code, env)
	}
	rr, _ = doReq(t, h, http.MethodGet, "/api/v1/me", nil, bearerHdr)
	if rr.Code != http.StatusUnauthorized {
		t.Fatalf("disabled user token expected 401, got %d", rr.Code)
	}
}
