package httpapi_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/accounting"
	"github.com/window-of-ynau/yunong/server/internal/auth"
	"github.com/window-of-ynau/yunong/server/internal/config"
	"github.com/window-of-ynau/yunong/server/internal/entitlement"
	"github.com/window-of-ynau/yunong/server/internal/gate"
	"github.com/window-of-ynau/yunong/server/internal/httpapi"
	"github.com/window-of-ynau/yunong/server/internal/kb"
	"github.com/window-of-ynau/yunong/server/internal/limiter"
	"github.com/window-of-ynau/yunong/server/internal/pg"
	"github.com/window-of-ynau/yunong/server/internal/proxy"
)

const secretUpstreamMarker = "SECRET_UPSTREAM_INTERNAL_LEAK_MARKER"

type sseFrame struct {
	Event string
	Data  string
}

func parseSSEFrames(raw []byte) []sseFrame {
	var out []sseFrame
	blocks := strings.Split(strings.ReplaceAll(string(raw), "\r\n", "\n"), "\n\n")
	for _, block := range blocks {
		if strings.TrimSpace(block) == "" {
			continue
		}
		var ev string
		var dataLines []string
		for _, line := range strings.Split(block, "\n") {
			if strings.HasPrefix(line, "event: ") {
				ev = strings.TrimPrefix(line, "event: ")
			} else if strings.HasPrefix(line, "data: ") {
				dataLines = append(dataLines, strings.TrimPrefix(line, "data: "))
			}
		}
		if ev != "" || len(dataLines) > 0 {
			out = append(out, sseFrame{Event: ev, Data: strings.Join(dataLines, "\n")})
		}
	}
	return out
}

func startMockUpstream(t *testing.T) *httptest.Server {
	t.Helper()
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasSuffix(r.URL.Path, "/v1/chat/completions"):
			var body struct {
				Model string `json:"model"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			switch body.Model {
			case "mock-ok":
				w.Header().Set("Content-Type", "text/event-stream")
				w.WriteHeader(http.StatusOK)
				flusher, _ := w.(http.Flusher)
				chunks := []string{
					`{"id":"c1","choices":[{"delta":{"content":"你好，"}}]}`,
					`{"id":"c1","choices":[{"delta":{"content":"云农"}}]}`,
					`{"id":"c1","choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":11,"completion_tokens":7}}`,
				}
				for _, c := range chunks {
					_, _ = io.WriteString(w, "data: "+c+"\n\n")
					if flusher != nil {
						flusher.Flush()
					}
				}
				_, _ = io.WriteString(w, "data: [DONE]\n\n")
			case "mock-500":
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(http.StatusInternalServerError)
				_, _ = io.WriteString(w, `{"error":"boom `+secretUpstreamMarker+`"}`)
			case "mock-html":
				w.Header().Set("Content-Type", "text/html")
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, `<html><body>502 proxy `+secretUpstreamMarker+`</body></html>`)
			case "mock-stream-error":
				w.Header().Set("Content-Type", "text/event-stream")
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, `data: {"error":{"message":"upstream failure `+secretUpstreamMarker+`"}}`+"\n\n")
			default:
				w.WriteHeader(http.StatusBadRequest)
			}
		default:
			// Mock hosted search endpoint
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusOK)
			_, _ = io.WriteString(w, `{"results":[{"title":"云南农业大学官网","url":"https://www.ynau.edu.cn","snippet":"云南农业大学教务与科研门户"}]}`)
		}
	}))
}

func newTestHarness(t *testing.T, upstreamURL string, opts ...func(*config.Config)) (http.Handler, *pg.MemoryStore, *accounting.AuditWriter, func()) {
	t.Helper()

	kek := bytes.Repeat([]byte{0x42}, 32)
	_, priv, err := kb.GenerateSigningKeyPair()
	if err != nil {
		t.Fatalf("GenerateSigningKeyPair: %v", err)
	}

	cfg := config.Config{
		BindAddr:                  "127.0.0.1:0",
		Version:                   "2.0.0-test",
		InviteRequired:            true,
		EntitlementRequired:       true,
		AllowedModels:             []string{"mock-*", "deepseek-chat"},
		ConcurrencyLimit:          10,
		ConcurrencyQueueMS:        1000,
		MaxInputTokens:            200,
		UpstreamBaseURL:           upstreamURL,
		UpstreamAPIKey:            "sk-test-upstream",
		AllowPrivateUpstream:      true,
		UpstreamConnectTimeout:    5 * time.Second,
		UpstreamFirstEventTimeout: 5 * time.Second,
		UpstreamIdleTimeout:       5 * time.Second,
		SSEHeartbeatInterval:      2 * time.Second,
		SearchProvider:            "mock",
		SearchUpstreamURL:         upstreamURL + "/search",
		SearchUpstreamKey:         "search-secret-key",
		UsageSamplePercent:        100,
		SampleSalt:                "4f3a9c1e7b2d8065af19c4e3b7d2508f6a1c9e4d3b7f2058c6a92e1d4b7f3085",
		AdminToken:                "adm-secret-token-12345",
		AccessTokenTTL:            time.Hour,
		RefreshTokenTTL:           24 * time.Hour,
		KBMasterKey:               kek,
		KBMasterKeyHex:            hex.EncodeToString(kek),
		KBSigningPrivKey:          priv,
		KBLeaseTTLHours:           48,
	}
	for _, fn := range opts {
		fn(&cfg)
	}

	store := pg.NewMemoryStore()
	hasher, err := auth.NewPasswordHasher(auth.Argon2Params{
		MemoryKiB:   8 * 1024,
		Time:        1,
		Threads:     1,
		SaltLen:     16,
		KeyLen:      32,
		MaxParallel: 4,
	})
	if err != nil {
		t.Fatalf("NewPasswordHasher: %v", err)
	}
	authSvc := auth.NewService(store, hasher, auth.ServiceConfig{
		InviteRequired:  cfg.InviteRequired,
		AccessTokenTTL:  cfg.AccessTokenTTL,
		RefreshTokenTTL: cfg.RefreshTokenTTL,
	})
	entSvc := entitlement.NewService(store, entitlement.ServiceConfigFromApp(cfg))
	turnGate := gate.NewTurnGate(cfg.ConcurrencyLimit, cfg.ConcurrencyQueueTimeout())
	auditWriter := accounting.NewAuditWriter(store, accounting.AuditWriterConfig{QueueCapacity: 256})

	auditSink := proxy.AuditSinkFunc(func(_ context.Context, ev proxy.AuditEvent) {
		auditWriter.Enqueue(pg.AuditEvent{
			UserID:   ev.UserID,
			Action:   ev.Action,
			Decision: ev.Decision,
			Reason:   ev.Reason,
			ReqID:    ev.RequestID,
		}, "")
	})
	usageSink := proxy.UsageSinkFunc(func(ctx context.Context, report proxy.UsageReport) {
		if accounting.ShouldSample(cfg.SampleSalt, report.UserID, report.TurnID, cfg.UsageSamplePercent) {
			_ = store.UpsertUsageSample(ctx, pg.UsageSample{
				UserID:    report.UserID,
				ReqID:     report.TurnID,
				TurnID:    report.TurnID,
				Model:     report.Model,
				Protocol:  report.Protocol,
				Channel:   "plan",
				Round:     int16(report.Round),
				TokensIn:  report.TokensIn,
				TokensOut: report.TokensOut,
				Estimated: report.Estimated,
			})
		}
	})

	chatProxy := proxy.NewChatProxy(proxy.ChatProxyConfig{
		Resolver:          &httpapi.ConfigUpstreamResolver{Config: cfg},
		AllowPrivate:      true,
		FirstEventTimeout: cfg.UpstreamFirstEventTimeout,
		IdleTimeout:       cfg.UpstreamIdleTimeout,
		HeartbeatInterval: cfg.SSEHeartbeatInterval,
		UsageSink:         usageSink,
		AuditSink:         auditSink,
	})
	searchProxy := proxy.NewSearchProxy(proxy.SearchProxyConfig{
		Provider:     cfg.SearchProvider,
		APIKey:       cfg.SearchUpstreamKey,
		BaseURL:      cfg.SearchUpstreamURL,
		AllowPrivate: true,
		AuditSink:    auditSink,
	})
	kbSvc, err := kb.NewService(
		&httpapi.PGKBRepository{Store: store},
		&httpapi.EntitlementKBChecker{Entitlement: entSvc},
		kb.Config{
			KEK:        cfg.KBMasterKey,
			SigningKey: cfg.KBSigningPrivKey,
			LeaseTTL:   cfg.KBLeaseTTL(),
		},
	)
	if err != nil {
		t.Fatalf("kb.NewService: %v", err)
	}

	deps := &httpapi.Dependencies{
		Config:           cfg,
		Store:            store,
		Auth:             authSvc,
		Entitlement:      entSvc,
		Gate:             turnGate,
		ChatProxy:        chatProxy,
		SearchProxy:      searchProxy,
		KB:               kbSvc,
		Audit:            auditWriter,
		Logger:           slog.New(slog.NewTextHandler(io.Discard, nil)),
		AuthIPLimiter:    limiter.NewBucketLimiter(limiter.Config{Rate: 100, Burst: 100}),
		AuthEmailLimiter: limiter.NewBucketLimiter(limiter.Config{Rate: 100, Burst: 100}),
		RefreshIPLimiter: limiter.NewBucketLimiter(limiter.Config{Rate: 100, Burst: 100}),
	}
	handler := httpapi.NewRouter(deps)

	cleanup := func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = auditWriter.Close(ctx)
	}
	return handler, store, auditWriter, cleanup
}

func doReq(t *testing.T, h http.Handler, method, path string, body any, headers map[string]string) (*httptest.ResponseRecorder, map[string]any) {
	t.Helper()
	var reader io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			t.Fatalf("marshal body: %v", err)
		}
		reader = bytes.NewReader(raw)
	}
	req := httptest.NewRequest(method, path, reader)
	req.RemoteAddr = "203.0.113.10:54321"
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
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

func TestFullHTTPAPIFlowEndToEnd(t *testing.T) {
	mockUp := startMockUpstream(t)
	defer mockUp.Close()

	h, store, auditWriter, cleanup := newTestHarness(t, mockUp.URL)
	defer cleanup()

	adminHdr := map[string]string{"Authorization": "Bearer adm-secret-token-12345"}

	// 1. /healthz and /readyz (no-DB smoke contract)
	rr, env := doReq(t, h, http.MethodGet, "/healthz", nil, nil)
	if rr.Code != http.StatusOK || env["ok"] != true {
		t.Fatalf("/healthz = %d %v", rr.Code, env)
	}
	data := env["data"].(map[string]any)
	if data["status"] != "alive" || data["version"] != "2.0.0-test" {
		t.Fatalf("/healthz data = %v", data)
	}

	rr, env = doReq(t, h, http.MethodGet, "/readyz", nil, nil)
	if rr.Code != http.StatusOK || env["data"].(map[string]any)["db"] != "not_configured" {
		t.Fatalf("/readyz = %d %v", rr.Code, env)
	}

	// 2. Admin auth rejects bad token
	rr, _ = doReq(t, h, http.MethodPost, "/internal/admin/invites", map[string]any{"count": 1}, map[string]string{"Authorization": "Bearer wrong"})
	if rr.Code != http.StatusUnauthorized {
		t.Fatalf("bad admin token expected 401, got %d", rr.Code)
	}

	// 3. Admin creates invite code
	rr, env = doReq(t, h, http.MethodPost, "/internal/admin/invites", map[string]any{"batch": "t1", "count": 1}, adminHdr)
	if rr.Code != http.StatusCreated {
		t.Fatalf("admin create invites = %d %v", rr.Code, env)
	}
	inviteCode := env["data"].(map[string]any)["codes"].([]any)[0].(string)

	// 4. Register without invite -> 403 INVITE_REQUIRED; valid invite -> 201
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/auth/register", map[string]any{
		"email": "student+signup@ynau.edu.cn", "password": "Password123!",
	}, nil)
	if rr.Code != http.StatusForbidden || env["error"].(map[string]any)["code"] != "INVITE_REQUIRED" {
		t.Fatalf("register without invite = %d %v", rr.Code, env)
	}

	rr, env = doReq(t, h, http.MethodPost, "/api/v1/auth/register", map[string]any{
		"email": "student+signup@ynau.edu.cn", "password": "Password123!", "invite_code": inviteCode,
	}, nil)
	if rr.Code != http.StatusCreated {
		t.Fatalf("register with invite = %d %v", rr.Code, env)
	}
	regData := env["data"].(map[string]any)
	accessTok := regData["access_token"].(string)
	userID := regData["user_id"].(string)
	bearerHdr := map[string]string{"Authorization": "Bearer " + accessTok}

	// 5. /api/v1/me shows inactive entitlement
	rr, env = doReq(t, h, http.MethodGet, "/api/v1/me", nil, bearerHdr)
	if rr.Code != http.StatusOK {
		t.Fatalf("/api/v1/me = %d %v", rr.Code, env)
	}
	if env["data"].(map[string]any)["entitlement"].(map[string]any)["active"] != false {
		t.Fatalf("expected inactive entitlement before redeem")
	}

	// 6. Paid endpoints MUST reject with 403 ENTITLEMENT_EXPIRED before redeem
	chatPayload := map[string]any{
		"session_id": "s1", "turn_id": "t1", "round": 1,
		"model": "mock-ok", "protocol": "openai_completions",
		"messages": []map[string]any{{"role": "user", "content": "你好"}},
	}
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/chat/stream", chatPayload, bearerHdr)
	if rr.Code != http.StatusForbidden || env["error"].(map[string]any)["code"] != "ENTITLEMENT_EXPIRED" {
		t.Fatalf("unpaid chat expected 403 ENTITLEMENT_EXPIRED, got %d %v", rr.Code, env)
	}

	rr, env = doReq(t, h, http.MethodPost, "/api/v1/search", map[string]any{"query": "ynau"}, bearerHdr)
	if rr.Code != http.StatusForbidden || env["error"].(map[string]any)["code"] != "ENTITLEMENT_EXPIRED" {
		t.Fatalf("unpaid search expected 403 ENTITLEMENT_EXPIRED, got %d %v", rr.Code, env)
	}

	rr, env = doReq(t, h, http.MethodPost, "/api/v1/kb/lease", map[string]any{"pack_id": "ynau-core"}, bearerHdr)
	if rr.Code != http.StatusForbidden || env["error"].(map[string]any)["code"] != "ENTITLEMENT_EXPIRED" {
		t.Fatalf("unpaid kb lease expected 403 ENTITLEMENT_EXPIRED, got %d %v", rr.Code, env)
	}

	// 7. Admin issues redeem code -> user redeems -> /api/v1/me active!
	rr, env = doReq(t, h, http.MethodPost, "/internal/admin/redeem-codes", map[string]any{
		"plan_code": "plan_30d", "valid_days": 30, "count": 1, "batch": "b1",
	}, adminHdr)
	if rr.Code != http.StatusCreated {
		t.Fatalf("admin create redeem codes = %d %v", rr.Code, env)
	}
	redeemCode := env["data"].(map[string]any)["codes"].([]any)[0].(string)

	rr, env = doReq(t, h, http.MethodPost, "/api/v1/entitlements/redeem", map[string]any{"code": redeemCode}, bearerHdr)
	if rr.Code != http.StatusOK {
		t.Fatalf("redeem failed = %d %v", rr.Code, env)
	}
	// Re-redeem fails with 400 INVALID_REDEEM_CODE
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/entitlements/redeem", map[string]any{"code": redeemCode}, bearerHdr)
	if rr.Code != http.StatusBadRequest || env["error"].(map[string]any)["code"] != "INVALID_REDEEM_CODE" {
		t.Fatalf("re-redeem expected 400 INVALID_REDEEM_CODE, got %d %v", rr.Code, env)
	}

	rr, env = doReq(t, h, http.MethodGet, "/api/v1/me", nil, bearerHdr)
	if env["data"].(map[string]any)["entitlement"].(map[string]any)["active"] != true {
		t.Fatalf("expected active entitlement after redeem")
	}

	// 8. Disallowed model -> 403 MODEL_NOT_ALLOWED
	disallowed := map[string]any{
		"session_id": "s1", "turn_id": "t-bad-model", "round": 1,
		"model": "gpt-5-secret", "protocol": "openai_completions",
		"messages": []map[string]any{{"role": "user", "content": "hi"}},
	}
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/chat/stream", disallowed, bearerHdr)
	if rr.Code != http.StatusForbidden || env["error"].(map[string]any)["code"] != "MODEL_NOT_ALLOWED" {
		t.Fatalf("disallowed model expected 403 MODEL_NOT_ALLOWED, got %d %v", rr.Code, env)
	}

	// 9. Oversized tool_call_id / CJK bypass -> 400 INPUT_TOO_LARGE (MaxInputTokens=200)
	oversized := map[string]any{
		"session_id": "s1", "turn_id": "t-big", "round": 1,
		"model": "mock-ok", "protocol": "openai_completions",
		"messages": []map[string]any{
			{"role": "tool", "tool_call_id": strings.Repeat("x", 1000), "content": "ok"},
		},
	}
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/chat/stream", oversized, bearerHdr)
	if rr.Code != http.StatusBadRequest || env["error"].(map[string]any)["code"] != "INPUT_TOO_LARGE" {
		t.Fatalf("oversized tool_call_id expected 400 INPUT_TOO_LARGE, got %d %v", rr.Code, env)
	}

	// 10. Allowed model full SSE stream (meta -> delta -> usage -> done) + usage sample recorded
	rr, _ = doReq(t, h, http.MethodPost, "/api/v1/chat/stream", chatPayload, bearerHdr)
	if rr.Code != http.StatusOK || !strings.Contains(rr.Header().Get("Content-Type"), "text/event-stream") {
		t.Fatalf("chat stream failed: %d ct=%q body=%s", rr.Code, rr.Header().Get("Content-Type"), rr.Body.String())
	}
	frames := parseSSEFrames(rr.Body.Bytes())
	if len(frames) < 4 || frames[0].Event != "meta" || frames[len(frames)-1].Event != "done" {
		t.Fatalf("unexpected SSE frames: %+v", frames)
	}
	var text strings.Builder
	hasUsage := false
	for _, f := range frames {
		if f.Event == "delta" {
			var d struct {
				Text string `json:"text"`
			}
			_ = json.Unmarshal([]byte(f.Data), &d)
			text.WriteString(d.Text)
		}
		if f.Event == "usage" {
			hasUsage = true
		}
	}
	if text.String() != "你好，云农" || !hasUsage {
		t.Fatalf("SSE delta=%q hasUsage=%v", text.String(), hasUsage)
	}
	if samples := store.UsageSamples(); len(samples) != 1 || samples[0].TokensIn != 11 || samples[0].TokensOut != 7 {
		t.Fatalf("unexpected usage_samples: %+v", samples)
	}

	// 11. Upstream 500, HTML, and stream-error sanitization (secret marker must NEVER leak)
	for _, tc := range []struct {
		model      string
		wantStatus int
		wantSSEErr bool
	}{
		{"mock-500", http.StatusBadGateway, false},
		{"mock-html", http.StatusBadGateway, false},
		{"mock-stream-error", http.StatusOK, true},
	} {
		p := map[string]any{
			"session_id": "s1", "turn_id": "t-" + tc.model, "round": 1,
			"model": tc.model, "protocol": "openai_completions",
			"messages": []map[string]any{{"role": "user", "content": "hi"}},
		}
		rr, _ = doReq(t, h, http.MethodPost, "/api/v1/chat/stream", p, bearerHdr)
		if rr.Code != tc.wantStatus {
			t.Fatalf("%s status = %d, want %d", tc.model, rr.Code, tc.wantStatus)
		}
		if strings.Contains(rr.Body.String(), secretUpstreamMarker) {
			t.Fatalf("%s leaked upstream marker: %s", tc.model, rr.Body.String())
		}
		if tc.wantSSEErr {
			fs := parseSSEFrames(rr.Body.Bytes())
			if len(fs) == 0 || fs[len(fs)-1].Event != "error" {
				t.Fatalf("mock-stream-error expected terminal event:error, got %+v", fs)
			}
		}
	}

	// 12. Hosted search returns 200 normalized hits
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/search", map[string]any{"query": "云南农业大学"}, bearerHdr)
	if rr.Code != http.StatusOK {
		t.Fatalf("search = %d %v", rr.Code, env)
	}
	sdata := env["data"].(map[string]any)
	if sdata["provider"] != "mock" || len(sdata["results"].([]any)) != 1 {
		t.Fatalf("unexpected search data: %v", sdata)
	}

	// 13. Commercial KB: Admin publish -> list packs (no DEK) -> diff (verify Ed25519 sig!) -> lease (32B DEK, 24..72h TTL)
	rr, env = doReq(t, h, http.MethodPost, "/internal/admin/packs/ynau-core/publish", map[string]any{
		"name":         "云农核心校规包",
		"description":  "教务与选课规则",
		"school_scope": "ynau",
		"entries": []map[string]any{
			{"entry_id": "e1", "category": "rules", "title": "学籍管理", "content": "内容1", "tags": "学籍"},
		},
	}, adminHdr)
	if rr.Code != http.StatusOK {
		t.Fatalf("admin publish kb = %d %v", rr.Code, env)
	}

	rr, env = doReq(t, h, http.MethodGet, "/api/v1/kb/packs", nil, bearerHdr)
	if rr.Code != http.StatusOK || strings.Contains(rr.Body.String(), "dek") {
		t.Fatalf("kb packs failed or leaked dek: %d %s", rr.Code, rr.Body.String())
	}

	rr, _ = doReq(t, h, http.MethodGet, "/api/v1/kb/packs/ynau-core/diff?since=0", nil, bearerHdr)
	if rr.Code != http.StatusOK {
		t.Fatalf("kb diff = %d %s", rr.Code, rr.Body.String())
	}
	var diffEnv struct {
		OK   bool            `json:"ok"`
		Data kb.DiffResponse `json:"data"`
	}
	if err := json.Unmarshal(rr.Body.Bytes(), &diffEnv); err != nil {
		t.Fatalf("unmarshal diff: %v", err)
	}
	pubKey, err := kb.DecodePublicKey(diffEnv.Data.SigningPubKey)
	if err != nil || len(pubKey) != ed25519.PublicKeySize {
		t.Fatalf("DecodePublicKey failed: %v", err)
	}
	canonical := kb.CanonicalDiffBytes(diffEnv.Data.PackID, diffEnv.Data.FromVersion, diffEnv.Data.LatestVersion, diffEnv.Data.KeyVersion, diffEnv.Data.Entries)
	if !kb.VerifyDiff(pubKey, canonical, diffEnv.Data.Signature) {
		t.Fatalf("KB diff Ed25519 signature verification FAILED")
	}

	rr, _ = doReq(t, h, http.MethodPost, "/api/v1/kb/lease", map[string]any{"pack_id": "ynau-core"}, bearerHdr)
	if rr.Code != http.StatusOK {
		t.Fatalf("kb lease = %d %s", rr.Code, rr.Body.String())
	}
	var leaseEnv struct {
		OK   bool             `json:"ok"`
		Data kb.LeaseResponse `json:"data"`
	}
	_ = json.Unmarshal(rr.Body.Bytes(), &leaseEnv)
	dekBytes, err := base64.StdEncoding.DecodeString(leaseEnv.Data.DEKB64)
	if err != nil || len(dekBytes) != 32 {
		t.Fatalf("expected 32B DEK, got len=%d err=%v", len(dekBytes), err)
	}
	if leaseEnv.Data.TTLHours < 24 || leaseEnv.Data.TTLHours > 72 {
		t.Fatalf("lease TTLHours=%d out of [24,72]", leaseEnv.Data.TTLHours)
	}

	// 14. Admin disable user -> existing token immediately 401!
	rr, env = doReq(t, h, http.MethodPost, "/internal/admin/users/"+userID+"/disable", nil, adminHdr)
	if rr.Code != http.StatusOK {
		t.Fatalf("admin disable user = %d %v", rr.Code, env)
	}
	rr, _ = doReq(t, h, http.MethodGet, "/api/v1/me", nil, bearerHdr)
	if rr.Code != http.StatusUnauthorized {
		t.Fatalf("disabled user's token expected 401, got %d", rr.Code)
	}

	// Flush audits and confirm error + deny audits were persisted.
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_ = auditWriter.Close(ctx)
	if len(store.AuditLogs()) == 0 {
		t.Fatalf("expected audit logs to be persisted")
	}
}

func TestRefreshReuseFamilyRevocationAndRateLimitAntiSpoofing(t *testing.T) {
	mockUp := startMockUpstream(t)
	defer mockUp.Close()

	trustedProxy, _ := netip.ParsePrefix("10.0.0.0/8")

	store := pg.NewMemoryStore()
	hasher, _ := auth.NewPasswordHasher(auth.Argon2Params{MemoryKiB: 8 * 1024, Time: 1, Threads: 1, SaltLen: 16, KeyLen: 32, MaxParallel: 4})
	cfg := config.Config{
		Version:         "2.0.0-test",
		InviteRequired:  false,
		TrustedProxies:  []netip.Prefix{trustedProxy},
		AccessTokenTTL:  time.Hour,
		RefreshTokenTTL: 24 * time.Hour,
	}
	authSvc := auth.NewService(store, hasher, auth.ServiceConfig{InviteRequired: false, AccessTokenTTL: time.Hour, RefreshTokenTTL: 24 * time.Hour})
	entSvc := entitlement.NewService(store, entitlement.ServiceConfigFromApp(cfg))
	auditWriter := accounting.NewAuditWriter(store, accounting.AuditWriterConfig{})
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		_ = auditWriter.Close(ctx)
	}()

	deps := &httpapi.Dependencies{
		Config:           cfg,
		Store:            store,
		Auth:             authSvc,
		Entitlement:      entSvc,
		Gate:             gate.NewTurnGate(10, time.Second),
		Audit:            auditWriter,
		Logger:           slog.New(slog.NewTextHandler(io.Discard, nil)),
		AuthIPLimiter:    limiter.NewBucketLimiter(limiter.Config{Rate: 0.01, Burst: 2}),
		AuthEmailLimiter: limiter.NewBucketLimiter(limiter.Config{Rate: 0.01, Burst: 2}),
		RefreshIPLimiter: limiter.NewBucketLimiter(limiter.Config{Rate: 10, Burst: 10}),
	}
	h := httpapi.NewRouter(deps)

	// 1. Register + refresh rotation + reuse family revocation!
	rr, env := doReq(t, h, http.MethodPost, "/api/v1/auth/register", map[string]any{
		"email": "alice@ynau.edu.cn", "password": "Password123!",
	}, nil)
	if rr.Code != http.StatusCreated {
		t.Fatalf("register = %d %v", rr.Code, env)
	}
	origRefresh := env["data"].(map[string]any)["refresh_token"].(string)

	rr, env = doReq(t, h, http.MethodPost, "/api/v1/auth/refresh", map[string]any{"refresh_token": origRefresh}, nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("first refresh = %d %v", rr.Code, env)
	}
	rotatedAccess := env["data"].(map[string]any)["access_token"].(string)

	// Replay origRefresh -> 401 TOKEN_REUSED AND rotatedAccess immediately revoked!
	rr, env = doReq(t, h, http.MethodPost, "/api/v1/auth/refresh", map[string]any{"refresh_token": origRefresh}, nil)
	if rr.Code != http.StatusUnauthorized || env["error"].(map[string]any)["code"] != "TOKEN_REUSED" {
		t.Fatalf("replayed refresh expected 401 TOKEN_REUSED, got %d %v", rr.Code, env)
	}
	rr, _ = doReq(t, h, http.MethodGet, "/api/v1/me", nil, map[string]string{"Authorization": "Bearer " + rotatedAccess})
	if rr.Code != http.StatusUnauthorized {
		t.Fatalf("rotated access token must be revoked after family revocation, got %d", rr.Code)
	}

	// 2. Normalized "+tag" email rate limit (burst=2): 3rd login with different +tag MUST be 429!
	for i, variant := range []string{"alice+a@ynau.edu.cn", "alice+b@ynau.edu.cn", "alice+c@ynau.edu.cn"} {
		body, _ := json.Marshal(map[string]any{"email": variant, "password": "WrongPassword!"})
		req := httptest.NewRequest(http.MethodPost, "/api/v1/auth/login", bytes.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		// Distinct client IPs via trusted proxy so ONLY the email limiter triggers!
		req.RemoteAddr = "10.0.0.1:443"
		req.Header.Set("X-Forwarded-For", "9.9.9.9, 198.51.100."+string(rune('1'+i))+", 10.0.0.5")
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if i < 2 && rec.Code != http.StatusUnauthorized {
			t.Fatalf("attempt %d expected 401, got %d", i+1, rec.Code)
		}
		if i == 2 && rec.Code != http.StatusTooManyRequests {
			t.Fatalf("3rd +tag attempt expected 429 RATE_LIMITED, got %d body=%s", rec.Code, rec.Body.String())
		}
	}

	// 3. Untrusted peer spoofing X-Forwarded-For CANNOT bypass IP rate limit (burst=2)!
	for i := 0; i < 3; i++ {
		body, _ := json.Marshal(map[string]any{"email": "other" + string(rune('a'+i)) + "@ynau.edu.cn", "password": "WrongPassword!"})
		req := httptest.NewRequest(http.MethodPost, "/api/v1/auth/login", bytes.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		req.RemoteAddr = "192.0.2.99:12345" // UNTRUSTED peer
		// Attacker tries to spoof a different leftmost XFF IP on every request.
		req.Header.Set("X-Forwarded-For", "1.1.1."+string(rune('1'+i)))
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if i == 2 && rec.Code != http.StatusTooManyRequests {
			t.Fatalf("untrusted XFF spoof attempt 3 expected 429 RATE_LIMITED, got %d", rec.Code)
		}
	}

	// 4. Empty AdminToken disables admin endpoints unconditionally (403 ADMIN_DISABLED).
	rr, env = doReq(t, h, http.MethodPost, "/internal/admin/invites", map[string]any{"count": 1}, map[string]string{"Authorization": "Bearer anything"})
	if rr.Code != http.StatusForbidden || env["error"].(map[string]any)["code"] != "ADMIN_DISABLED" {
		t.Fatalf("empty AdminToken expected 403 ADMIN_DISABLED, got %d %v", rr.Code, env)
	}
}
