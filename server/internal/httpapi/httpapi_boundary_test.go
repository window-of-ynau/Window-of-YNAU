package httpapi_test

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/auth"
	"github.com/window-of-ynau/yunong/server/internal/config"
	"github.com/window-of-ynau/yunong/server/internal/entitlement"
	"github.com/window-of-ynau/yunong/server/internal/gate"
	"github.com/window-of-ynau/yunong/server/internal/httpapi"
	"github.com/window-of-ynau/yunong/server/internal/kb"
	"github.com/window-of-ynau/yunong/server/internal/limiter"
	"github.com/window-of-ynau/yunong/server/internal/pg"
)

func doRawReq(t *testing.T, h http.Handler, method, path string, rawBody []byte, headers map[string]string) (*httptest.ResponseRecorder, map[string]any) {
	t.Helper()
	var reader io.Reader
	if rawBody != nil {
		reader = bytes.NewReader(rawBody)
	}
	req := httptest.NewRequest(method, path, reader)
	req.RemoteAddr = "203.0.113.10:54321"
	req.Header.Set("Content-Type", "application/json")
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rr := httptest.NewRecorder()
	h.ServeHTTP(rr, req)

	var parsed map[string]any
	if strings.Contains(rr.Header().Get("Content-Type"), "application/json") {
		_ = json.Unmarshal(rr.Body.Bytes(), &parsed)
	}
	return rr, parsed
}

func registerAndRedeem(t *testing.T, h http.Handler, email string) (userID, accessTok string) {
	t.Helper()
	rr, env := doReq(t, h, http.MethodPost, "/api/v1/auth/register", map[string]any{
		"email":    email,
		"password": "Password123!",
	}, nil)
	if rr.Code != http.StatusCreated {
		t.Fatalf("register %s = %d %v", email, rr.Code, env)
	}
	data := env["data"].(map[string]any)
	userID = data["user_id"].(string)
	accessTok = data["access_token"].(string)

	adminHdr := map[string]string{"X-Admin-Token": "adm-secret-token-12345"}
	rr, env = doReq(t, h, http.MethodPost, "/internal/admin/redeem-codes", map[string]any{
		"plan_code": "plan_30d", "valid_days": 30, "count": 1,
	}, adminHdr)
	if rr.Code != http.StatusCreated {
		t.Fatalf("admin create redeem code = %d %v", rr.Code, env)
	}
	code := env["data"].(map[string]any)["codes"].([]any)[0].(string)

	rr, env = doReq(t, h, http.MethodPost, "/api/v1/entitlements/redeem", map[string]any{"code": code}, map[string]string{
		"Authorization": "Bearer " + accessTok,
	})
	if rr.Code != http.StatusOK {
		t.Fatalf("redeem = %d %v", rr.Code, env)
	}
	return userID, accessTok
}

func TestHTTPAPI_BodyLimitsAndMalformedJSON(t *testing.T) {
	mockUp := startMockUpstream(t)
	defer mockUp.Close()

	h, _, _, cleanup := newTestHarness(t, mockUp.URL, func(c *config.Config) {
		c.InviteRequired = false
	})
	defer cleanup()

	_, tok := registerAndRedeem(t, h, "body@ynau.edu.cn")
	authHdr := map[string]string{"Authorization": "Bearer " + tok}

	// 1. Oversized small endpoint body (>64 KiB) -> 413 PAYLOAD_TOO_LARGE
	oversizedSmall := []byte(`{"email":"` + strings.Repeat("a", 66*1024) + `","password":"Password123!"}`)
	rr, env := doRawReq(t, h, http.MethodPost, "/api/v1/auth/login", oversizedSmall, nil)
	if rr.Code != http.StatusRequestEntityTooLarge || env["error"].(map[string]any)["code"] != "PAYLOAD_TOO_LARGE" {
		t.Fatalf("oversized login expected 413 PAYLOAD_TOO_LARGE, got %d %v", rr.Code, env)
	}

	// 2. Oversized chat body (>2 MiB) -> 413 PAYLOAD_TOO_LARGE
	oversizedChat := []byte(`{"session_id":"s1","turn_id":"t1","model":"mock-ok","protocol":"openai_completions","messages":[{"role":"user","content":"` + strings.Repeat("x", (2<<20)+1024) + `"}]}`)
	rr, env = doRawReq(t, h, http.MethodPost, "/api/v1/chat/stream", oversizedChat, authHdr)
	if rr.Code != http.StatusRequestEntityTooLarge || env["error"].(map[string]any)["code"] != "PAYLOAD_TOO_LARGE" {
		t.Fatalf("oversized chat expected 413 PAYLOAD_TOO_LARGE, got %d %v", rr.Code, env)
	}

	// 3. Malformed JSON, empty body, and trailing garbage -> 400 INVALID_JSON
	for _, tc := range []struct {
		name string
		body []byte
	}{
		{"empty body", []byte{}},
		{"broken json", []byte(`{"email":`)},
		{"trailing garbage", []byte(`{"email":"a@b.com","password":"Password123!"}{"extra":1}`)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			rr, env := doRawReq(t, h, http.MethodPost, "/api/v1/auth/login", tc.body, nil)
			if rr.Code != http.StatusBadRequest || env["error"].(map[string]any)["code"] != "INVALID_JSON" {
				t.Fatalf("%s expected 400 INVALID_JSON, got %d %v", tc.name, rr.Code, env)
			}
		})
	}
}

func TestHTTPAPI_AdminAuthAndAdminEndpoints(t *testing.T) {
	mockUp := startMockUpstream(t)
	defer mockUp.Close()

	h, _, _, cleanup := newTestHarness(t, mockUp.URL, func(c *config.Config) {
		c.InviteRequired = false
	})
	defer cleanup()

	// Missing admin token -> 401 UNAUTHORIZED
	rr, env := doReq(t, h, http.MethodPost, "/internal/admin/invites", map[string]any{"count": 1}, nil)
	if rr.Code != http.StatusUnauthorized || env["error"].(map[string]any)["code"] != "UNAUTHORIZED" {
		t.Fatalf("missing admin token expected 401 UNAUTHORIZED, got %d %v", rr.Code, env)
	}

	// Wrong X-Admin-Token -> 401 UNAUTHORIZED
	rr, env = doReq(t, h, http.MethodPost, "/internal/admin/invites", map[string]any{"count": 1}, map[string]string{
		"X-Admin-Token": "wrong-admin-token",
	})
	if rr.Code != http.StatusUnauthorized || env["error"].(map[string]any)["code"] != "UNAUTHORIZED" {
		t.Fatalf("wrong X-Admin-Token expected 401 UNAUTHORIZED, got %d %v", rr.Code, env)
	}

	// Valid X-Admin-Token works; test grant entitlement & user not found.
	adminHdr := map[string]string{"X-Admin-Token": "adm-secret-token-12345"}
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/auth/register", map[string]any{
		"email": "admingrant@ynau.edu.cn", "password": "Password123!",
	}, nil)
	if rr.Code != http.StatusCreated {
		t.Fatalf("register = %d %v", rr.Code, env)
	}
	userID := env["data"].(map[string]any)["user_id"].(string)
	tok := env["data"].(map[string]any)["access_token"].(string)

	rr, env = doReq(t, h, http.MethodPost, "/internal/admin/users/"+userID+"/entitlements", map[string]any{
		"plan_code": "plan_vip", "valid_days": 14,
	}, adminHdr)
	if rr.Code != http.StatusCreated || env["data"].(map[string]any)["plan_code"] != "plan_vip" {
		t.Fatalf("admin grant entitlement = %d %v", rr.Code, env)
	}

	// Invalid valid_days -> 400 INVALID_INPUT; unknown user -> 404 USER_NOT_FOUND.
	rr, env = doReq(t, h, http.MethodPost, "/internal/admin/users/"+userID+"/entitlements", map[string]any{
		"valid_days": 0,
	}, adminHdr)
	if rr.Code != http.StatusBadRequest || env["error"].(map[string]any)["code"] != "INVALID_INPUT" {
		t.Fatalf("invalid valid_days expected 400, got %d %v", rr.Code, env)
	}
	rr, env = doReq(t, h, http.MethodPost, "/internal/admin/users/no-such-user/entitlements", map[string]any{
		"valid_days": 7,
	}, adminHdr)
	if rr.Code != http.StatusNotFound || env["error"].(map[string]any)["code"] != "USER_NOT_FOUND" {
		t.Fatalf("unknown user grant expected 404 USER_NOT_FOUND, got %d %v", rr.Code, env)
	}
	rr, env = doReq(t, h, http.MethodPost, "/internal/admin/users/no-such-user/disable", nil, adminHdr)
	if rr.Code != http.StatusNotFound || env["error"].(map[string]any)["code"] != "USER_NOT_FOUND" {
		t.Fatalf("unknown user disable expected 404 USER_NOT_FOUND, got %d %v", rr.Code, env)
	}

	// /api/v1/me shows active entitlement from admin grant.
	rr, env = doReq(t, h, http.MethodGet, "/api/v1/me", nil, map[string]string{"Authorization": "Bearer " + tok})
	if rr.Code != http.StatusOK {
		t.Fatalf("/api/v1/me = %d %v", rr.Code, env)
	}
	entMap := env["data"].(map[string]any)["entitlement"].(map[string]any)
	if entMap["active"] != true || entMap["plan_code"] != "plan_vip" || entMap["expires_at"] == nil {
		t.Fatalf("unexpected /api/v1/me entitlement: %v", entMap)
	}
}

func TestHTTPAPI_LogoutAndMeAnd404And405(t *testing.T) {
	mockUp := startMockUpstream(t)
	defer mockUp.Close()

	h, _, _, cleanup := newTestHarness(t, mockUp.URL, func(c *config.Config) {
		c.InviteRequired = false
	})
	defer cleanup()

	// 404 & 405 JSON envelopes
	rr, env := doReq(t, h, http.MethodGet, "/api/v1/does-not-exist", nil, nil)
	if rr.Code != http.StatusNotFound || env["ok"] != false || env["error"].(map[string]any)["code"] != "NOT_FOUND" || env["request_id"] == "" {
		t.Fatalf("404 envelope unexpected: %d %v", rr.Code, env)
	}
	rr, env = doReq(t, h, http.MethodDelete, "/healthz", nil, nil)
	if rr.Code != http.StatusMethodNotAllowed || env["ok"] != false || env["error"].(map[string]any)["code"] != "METHOD_NOT_ALLOWED" || env["request_id"] == "" {
		t.Fatalf("405 envelope unexpected: %d %v", rr.Code, env)
	}

	// Register -> /api/v1/me inactive -> /api/v1/auth/logout -> token rejected
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/auth/register", map[string]any{
		"email": "logout@ynau.edu.cn", "password": "Password123!",
	}, nil)
	if rr.Code != http.StatusCreated {
		t.Fatalf("register = %d %v", rr.Code, env)
	}
	tok := env["data"].(map[string]any)["access_token"].(string)
	hdr := map[string]string{"Authorization": "Bearer " + tok}

	rr, env = doReq(t, h, http.MethodGet, "/api/v1/me", nil, hdr)
	if rr.Code != http.StatusOK || env["data"].(map[string]any)["entitlement"].(map[string]any)["active"] != false {
		t.Fatalf("/api/v1/me inactive check failed: %d %v", rr.Code, env)
	}

	rr, env = doReq(t, h, http.MethodPost, "/api/v1/auth/logout", nil, hdr)
	if rr.Code != http.StatusOK || env["data"].(map[string]any)["revoked"] != true {
		t.Fatalf("logout failed: %d %v", rr.Code, env)
	}

	rr, env = doReq(t, h, http.MethodGet, "/api/v1/me", nil, hdr)
	if rr.Code != http.StatusUnauthorized || env["error"].(map[string]any)["code"] != "UNAUTHORIZED" {
		t.Fatalf("post-logout /api/v1/me expected 401, got %d %v", rr.Code, env)
	}
}

func TestHTTPAPI_KBLeaseExpiredAndDiffErrors(t *testing.T) {
	now := time.Date(2026, 11, 1, 0, 0, 0, 0, time.UTC)
	store := pg.NewMemoryStore()
	store.SetClock(func() time.Time { return now })

	hasher, err := auth.NewPasswordHasher(auth.Argon2Params{MemoryKiB: 8 * 1024, Time: 1, Threads: 1, SaltLen: 16, KeyLen: 32, MaxParallel: 4})
	if err != nil {
		t.Fatalf("NewPasswordHasher: %v", err)
	}
	cfg := config.Config{
		InviteRequired:      false,
		EntitlementRequired: true,
		AllowedModels:       []string{"mock-*"},
		AccessTokenTTL:      48 * time.Hour,
		RefreshTokenTTL:     72 * time.Hour,
		KBMasterKey:         bytes.Repeat([]byte{0x22}, 32),
		KBLeaseTTLHours:     48,
	}
	_, priv, err := kb.GenerateSigningKeyPair()
	if err != nil {
		t.Fatalf("GenerateSigningKeyPair: %v", err)
	}
	cfg.KBSigningPrivKey = priv

	authSvc := auth.NewService(store, hasher, auth.ServiceConfig{
		InviteRequired:  false,
		AccessTokenTTL:  48 * time.Hour,
		RefreshTokenTTL: 72 * time.Hour,
		Now:             func() time.Time { return now },
	})
	entSvc := entitlement.NewService(store, entitlement.ServiceConfig{
		Required:      true,
		AllowedModels: cfg.AllowedModels,
		Now:           func() time.Time { return now },
	})
	kbSvc, err := kb.NewService(
		&httpapi.PGKBRepository{Store: store},
		&httpapi.EntitlementKBChecker{Entitlement: entSvc},
		kb.Config{KEK: cfg.KBMasterKey, SigningKey: cfg.KBSigningPrivKey, LeaseTTL: cfg.KBLeaseTTL()},
	)
	if err != nil {
		t.Fatalf("kb.NewService: %v", err)
	}

	h := httpapi.NewRouter(&httpapi.Dependencies{
		Config:           cfg,
		Store:            store,
		Auth:             authSvc,
		Entitlement:      entSvc,
		Gate:             gate.NewTurnGate(10, time.Second),
		KB:               kbSvc,
		Logger:           slog.New(slog.NewTextHandler(io.Discard, nil)),
		AuthIPLimiter:    limiter.NewBucketLimiter(limiter.Config{Rate: 100, Burst: 100}),
		AuthEmailLimiter: limiter.NewBucketLimiter(limiter.Config{Rate: 100, Burst: 100}),
		RefreshIPLimiter: limiter.NewBucketLimiter(limiter.Config{Rate: 100, Burst: 100}),
	})

	reg, err := authSvc.Register(context.Background(), auth.RegisterRequest{Email: "kb@ynau.edu.cn", Password: "Password123!"})
	if err != nil {
		t.Fatalf("Register: %v", err)
	}
	if _, err := entSvc.GrantAdmin(context.Background(), reg.User.ID, "plan_1d", 1); err != nil {
		t.Fatalf("GrantAdmin: %v", err)
	}
	hdr := map[string]string{"Authorization": "Bearer " + reg.AccessToken}

	// While active: invalid since -> 400 INVALID_QUERY; missing pack -> 404 PACK_NOT_FOUND.
	rr, env := doReq(t, h, http.MethodGet, "/api/v1/kb/packs/missing-pack/diff?since=notanumber", nil, hdr)
	if rr.Code != http.StatusBadRequest || env["error"].(map[string]any)["code"] != "INVALID_QUERY" {
		t.Fatalf("invalid since expected 400 INVALID_QUERY, got %d %v", rr.Code, env)
	}
	rr, env = doReq(t, h, http.MethodGet, "/api/v1/kb/packs/missing-pack/diff?since=-1", nil, hdr)
	if rr.Code != http.StatusBadRequest || env["error"].(map[string]any)["code"] != "INVALID_QUERY" {
		t.Fatalf("negative since expected 400 INVALID_QUERY, got %d %v", rr.Code, env)
	}
	rr, env = doReq(t, h, http.MethodGet, "/api/v1/kb/packs/missing-pack/diff?since=0", nil, hdr)
	if rr.Code != http.StatusNotFound || env["error"].(map[string]any)["code"] != "PACK_NOT_FOUND" {
		t.Fatalf("missing pack diff expected 404 PACK_NOT_FOUND, got %d %v", rr.Code, env)
	}

	// Advance clock past 1d entitlement expiry -> POST /api/v1/kb/lease returns 403 ENTITLEMENT_EXPIRED.
	now = now.Add(25 * time.Hour)
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/kb/lease", map[string]any{"pack_id": "ynau-core"}, hdr)
	if rr.Code != http.StatusForbidden || env["error"].(map[string]any)["code"] != "ENTITLEMENT_EXPIRED" {
		t.Fatalf("expired entitlement kb lease expected 403 ENTITLEMENT_EXPIRED, got %d %v", rr.Code, env)
	}
}

func TestHTTPAPI_ChatStreamBoundariesAndConcurrentInFlight(t *testing.T) {
	started := make(chan struct{})
	release := make(chan struct{})
	var closeOnce sync.Once

	blockingUpstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasSuffix(r.URL.Path, "/v1/chat/completions") {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		closeOnce.Do(func() { close(started) })
		<-release
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, `data: {"id":"c1","choices":[{"delta":{"content":"ok"}}]}`+"\n\n")
		_, _ = io.WriteString(w, `data: {"id":"c1","choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":2}}`+"\n\n")
		_, _ = io.WriteString(w, "data: [DONE]\n\n")
	}))
	defer blockingUpstream.Close()

	h, _, _, cleanup := newTestHarness(t, blockingUpstream.URL, func(c *config.Config) {
		c.InviteRequired = false
		c.MaxInputTokens = 150
	})
	defer cleanup()

	_, tok := registerAndRedeem(t, h, "chat@ynau.edu.cn")
	hdr := map[string]string{"Authorization": "Bearer " + tok}

	// Model not allowed -> 403 MODEL_NOT_ALLOWED
	rr, env := doReq(t, h, http.MethodPost, "/api/v1/chat/stream", map[string]any{
		"session_id": "s1", "turn_id": "t-disallowed", "round": 1,
		"model": "forbidden-model", "protocol": "openai_completions",
		"messages": []map[string]any{{"role": "user", "content": "hi"}},
	}, hdr)
	if rr.Code != http.StatusForbidden || env["error"].(map[string]any)["code"] != "MODEL_NOT_ALLOWED" {
		t.Fatalf("disallowed model expected 403 MODEL_NOT_ALLOWED, got %d %v", rr.Code, env)
	}

	// Input too large via estimated_input_tokens -> 400 INPUT_TOO_LARGE
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/chat/stream", map[string]any{
		"session_id": "s1", "turn_id": "t-large", "round": 1,
		"model": "mock-ok", "protocol": "openai_completions",
		"estimated_input_tokens": 999,
		"messages":               []map[string]any{{"role": "user", "content": "hi"}},
	}, hdr)
	if rr.Code != http.StatusBadRequest || env["error"].(map[string]any)["code"] != "INPUT_TOO_LARGE" {
		t.Fatalf("oversized input expected 400 INPUT_TOO_LARGE, got %d %v", rr.Code, env)
	}

	// Concurrent turn in-flight -> 429 RATE_LIMITED
	firstDone := make(chan *httptest.ResponseRecorder, 1)
	go func() {
		rec, _ := doReq(t, h, http.MethodPost, "/api/v1/chat/stream", map[string]any{
			"session_id": "s1", "turn_id": "turn-live", "round": 1,
			"model": "mock-ok", "protocol": "openai_completions",
			"messages": []map[string]any{{"role": "user", "content": "hello"}},
		}, hdr)
		firstDone <- rec
	}()

	select {
	case <-started:
	case <-time.After(3 * time.Second):
		close(release)
		t.Fatal("timed out waiting for first stream to reach upstream")
	}

	// Same turn_id in-flight -> 429 RATE_LIMITED
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/chat/stream", map[string]any{
		"session_id": "s1", "turn_id": "turn-live", "round": 1,
		"model": "mock-ok", "protocol": "openai_completions",
		"messages": []map[string]any{{"role": "user", "content": "hello"}},
	}, hdr)
	if rr.Code != http.StatusTooManyRequests || env["error"].(map[string]any)["code"] != "RATE_LIMITED" {
		close(release)
		t.Fatalf("same turn in-flight expected 429 RATE_LIMITED, got %d %v", rr.Code, env)
	}

	// Different turn_id for same user -> 429 RATE_LIMITED
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/chat/stream", map[string]any{
		"session_id": "s1", "turn_id": "turn-other", "round": 1,
		"model": "mock-ok", "protocol": "openai_completions",
		"messages": []map[string]any{{"role": "user", "content": "hello"}},
	}, hdr)
	if rr.Code != http.StatusTooManyRequests || env["error"].(map[string]any)["code"] != "RATE_LIMITED" {
		close(release)
		t.Fatalf("user in-flight expected 429 RATE_LIMITED, got %d %v", rr.Code, env)
	}

	close(release)
	firstRec := <-firstDone
	if firstRec.Code != http.StatusOK {
		t.Fatalf("first stream expected 200, got %d body=%s", firstRec.Code, firstRec.Body.String())
	}
}

func TestHTTPAPI_RecovererAndRealIPMiddlewares(t *testing.T) {
	// 1. RecovererMiddleware catches panic before WriteHeader and returns sanitized 500 JSON.
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	panicking := httpapi.RequestIDMiddleware(httpapi.RecovererMiddleware(logger)(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		panic("boom-secret-stack-value")
	})))

	req := httptest.NewRequest(http.MethodGet, "/panic", nil)
	rr := httptest.NewRecorder()
	panicking.ServeHTTP(rr, req)

	if rr.Code != http.StatusInternalServerError {
		t.Fatalf("panic recovery status = %d, want 500", rr.Code)
	}
	if strings.Contains(rr.Body.String(), "boom-secret-stack-value") {
		t.Fatalf("panic recovery leaked panic value: %s", rr.Body.String())
	}
	var env map[string]any
	if err := json.Unmarshal(rr.Body.Bytes(), &env); err != nil {
		t.Fatalf("invalid JSON from panic recovery: %v", err)
	}
	if env["ok"] != false || env["error"].(map[string]any)["code"] != "INTERNAL_ERROR" || env["request_id"] == "" {
		t.Fatalf("unexpected panic recovery envelope: %v", env)
	}

	// Panic after WriteHeader(200) must not crash or overwrite status.
	postHeaderPanic := httpapi.RecovererMiddleware(logger)(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusAccepted)
		_, _ = w.Write([]byte("partial"))
		panic("late-panic")
	}))
	rr2 := httptest.NewRecorder()
	postHeaderPanic.ServeHTTP(rr2, httptest.NewRequest(http.MethodGet, "/late", nil))
	if rr2.Code != http.StatusAccepted || rr2.Body.String() != "partial" {
		t.Fatalf("post-header panic unexpected result: %d %q", rr2.Code, rr2.Body.String())
	}

	// 2. RealIPMiddleware: trusted vs untrusted X-Forwarded-For.
	trustedProxy := netip.MustParsePrefix("10.0.0.0/8")
	var captured netip.Addr
	realIPHandler := httpapi.RealIPMiddleware([]netip.Prefix{trustedProxy})(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		captured = httpapi.ClientIPFromContext(r.Context())
		w.WriteHeader(http.StatusOK)
	}))

	// Trusted peer -> uses rightmost untrusted XFF IP.
	rTrusted := httptest.NewRequest(http.MethodGet, "/", nil)
	rTrusted.RemoteAddr = "10.0.0.5:443"
	rTrusted.Header.Set("X-Forwarded-For", "1.1.1.1, 198.51.100.42, 10.0.0.9")
	realIPHandler.ServeHTTP(httptest.NewRecorder(), rTrusted)
	if captured != netip.MustParseAddr("198.51.100.42") {
		t.Fatalf("trusted XFF extracted %v, want 198.51.100.42", captured)
	}

	// Untrusted peer -> ignores spoofed XFF and uses RemoteAddr.
	rUntrusted := httptest.NewRequest(http.MethodGet, "/", nil)
	rUntrusted.RemoteAddr = "192.0.2.77:5555"
	rUntrusted.Header.Set("X-Forwarded-For", "8.8.8.8")
	realIPHandler.ServeHTTP(httptest.NewRecorder(), rUntrusted)
	if captured != netip.MustParseAddr("192.0.2.77") {
		t.Fatalf("untrusted XFF extracted %v, want 192.0.2.77", captured)
	}
}

func TestHTTPAPI_RedTeamHardening(t *testing.T) {
	mockUp := startMockUpstream(t)
	defer mockUp.Close()

	h, _, _, cleanup := newTestHarness(t, mockUp.URL, func(c *config.Config) {
		c.InviteRequired = false
		c.EntitlementRequired = true
		c.AllowedModels = []string{"gpt-4o-mini"}
	})
	defer cleanup()

	_, tok := registerAndRedeem(t, h, "redteam@example.com")
	authHdr := map[string]string{"Authorization": "Bearer " + tok}

	// 1. Redeem endpoint enforces per-user rate limit (burst=5; 1 already consumed in setup).
	got429 := false
	for i := 0; i < 8; i++ {
		rr, env := doReq(t, h, http.MethodPost, "/api/v1/entitlements/redeem", map[string]any{
			"code": "YN-0000-0000-0000",
		}, authHdr)
		if rr.Code == http.StatusTooManyRequests {
			if errObj, _ := env["error"].(map[string]any); errObj["code"] != "RATE_LIMITED" {
				t.Fatalf("expected RATE_LIMITED, got %v", env)
			}
			got429 = true
			break
		}
	}
	if !got429 {
		t.Fatal("expected /api/v1/entitlements/redeem to trigger 429 RATE_LIMITED under brute force")
	}

	// 2. Unbounded max_output_tokens (>32768) and temperature (>2.0) rejected with 422.
	rr, env := doReq(t, h, http.MethodPost, "/api/v1/chat/stream", map[string]any{
		"session_id":        "s-rt",
		"turn_id":           "t-rt-1",
		"model":             "gpt-4o-mini",
		"protocol":          "openai_completions",
		"max_output_tokens": 999999,
		"messages":          []map[string]any{{"role": "user", "content": "hi"}},
	}, authHdr)
	if rr.Code != http.StatusUnprocessableEntity {
		t.Fatalf("oversized max_output_tokens = %d %v, want 422", rr.Code, env)
	}

	temp := 5.5
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/chat/stream", map[string]any{
		"session_id":  "s-rt",
		"turn_id":     "t-rt-2",
		"model":       "gpt-4o-mini",
		"protocol":    "openai_completions",
		"temperature": temp,
		"messages":    []map[string]any{{"role": "user", "content": "hi"}},
	}, authHdr)
	if rr.Code != http.StatusUnprocessableEntity {
		t.Fatalf("invalid temperature = %d %v, want 422", rr.Code, env)
	}

	// 3. Path-traversal pack_id (".." / ".hidden") rejected cleanly with 400 INVALID_INPUT.
	adminHdr := map[string]string{"X-Admin-Token": "adm-secret-token-12345"}
	for _, badPack := range []string{"..", ".hidden", "foo..bar"} {
		rr, env = doReq(t, h, http.MethodPost, "/internal/admin/packs/"+badPack+"/publish", map[string]any{
			"name":    "bad",
			"entries": []map[string]any{{"entry_id": "e1", "title": "t", "content": "c"}},
		}, adminHdr)
		if rr.Code != http.StatusBadRequest {
			t.Fatalf("pack_id %q = %d %v, want 400", badPack, rr.Code, env)
		}
	}
}
