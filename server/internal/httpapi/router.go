package httpapi

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/go-chi/chi/v5"
	"github.com/window-of-ynau/yunong/server/internal/accounting"
	"github.com/window-of-ynau/yunong/server/internal/auth"
	"github.com/window-of-ynau/yunong/server/internal/config"
	"github.com/window-of-ynau/yunong/server/internal/entitlement"
	"github.com/window-of-ynau/yunong/server/internal/gate"
	"github.com/window-of-ynau/yunong/server/internal/kb"
	"github.com/window-of-ynau/yunong/server/internal/limiter"
	"github.com/window-of-ynau/yunong/server/internal/pg"
	"github.com/window-of-ynau/yunong/server/internal/proxy"
)

// Dependencies wires all domain services needed by the chi/v5 HTTP router.
type Dependencies struct {
	Config      config.Config
	Store       pg.Store
	Auth        *auth.Service
	Entitlement *entitlement.Service
	Gate        *gate.TurnGate
	ChatProxy   *proxy.ChatProxy
	SearchProxy *proxy.SearchProxy
	Embedder    proxy.Embedder
	Reranker    proxy.Reranker
	KB          *kb.Service
	Audit       *accounting.AuditWriter
	Logger      *slog.Logger

	AuthIPLimiter    *limiter.BucketLimiter
	AuthEmailLimiter *limiter.BucketLimiter
	RefreshIPLimiter *limiter.BucketLimiter
	RedeemLimiter    *limiter.BucketLimiter
	SearchLimiter    *limiter.BucketLimiter
	KBLimiter        *limiter.BucketLimiter
}

// NewDefaultDependencies builds production-wired Dependencies from Config and pg.Store,
// returning a graceful cleanup function that stops background sweeps and drains AuditWriter.
func NewDefaultDependencies(cfg config.Config, store pg.Store, logger *slog.Logger) (*Dependencies, func(context.Context) error, error) {
	if logger == nil {
		logger = slog.Default()
	}

	hasher, err := auth.NewPasswordHasher(auth.DefaultArgon2Params())
	if err != nil {
		return nil, nil, fmt.Errorf("httpapi: init password hasher: %w", err)
	}
	authSvc := auth.NewService(store, hasher, auth.ServiceConfig{
		InviteRequired:  cfg.InviteRequired,
		AccessTokenTTL:  cfg.AccessTokenTTL,
		RefreshTokenTTL: cfg.RefreshTokenTTL,
	})
	entSvc := entitlement.NewService(store, entitlement.ServiceConfigFromApp(cfg))
	turnGate := gate.NewTurnGate(cfg.ConcurrencyLimit, cfg.ConcurrencyQueueTimeout())
	auditWriter := accounting.NewAuditWriter(store, accounting.AuditWriterConfig{})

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
		auditWriter.Enqueue(pg.AuditEvent{
			UserID:   report.UserID,
			Action:   "chat.stream",
			Target:   report.Model,
			Decision: "allow",
			ReqID:    report.TurnID,
		}, "")
		if !accounting.ShouldSample(cfg.SampleSalt, report.UserID, report.TurnID, cfg.UsageSamplePercent) {
			return
		}
		writeCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer cancel()
		round := int16(report.Round)
		if round < 1 {
			round = 1
		}
		if err := store.UpsertUsageSample(writeCtx, pg.UsageSample{
			UserID:    report.UserID,
			ReqID:     report.TurnID,
			TurnID:    report.TurnID,
			Model:     report.Model,
			Protocol:  report.Protocol,
			Channel:   "plan",
			Round:     round,
			TokensIn:  report.TokensIn,
			TokensOut: report.TokensOut,
			Estimated: report.Estimated,
		}); err != nil {
			logger.Warn("usage sample upsert failed", "err", err)
		}
	})

	userAgent := "Yunong-Server/" + cfg.Version
	upstreamPool := NewConfigUpstreamPool(cfg)

	chatProxy := proxy.NewChatProxy(proxy.ChatProxyConfig{
		Pool:              upstreamPool,
		UserAgent:         userAgent,
		SendSessionHeader: cfg.UpstreamSendSessionHeader,
		MaxAttempts:       cfg.UpstreamMaxAttempts,
		AllowPrivate:      cfg.AllowPrivateUpstream,
		FirstEventTimeout: cfg.UpstreamFirstEventTimeout,
		IdleTimeout:       cfg.UpstreamIdleTimeout,
		HeartbeatInterval: cfg.SSEHeartbeatInterval,
		UsageSink:         usageSink,
		AuditSink:         auditSink,
	})

	var searchProxy *proxy.SearchProxy
	if cfg.SearchProvider != "" {
		searchProxy = proxy.NewSearchProxy(proxy.SearchProxyConfig{
			Pool:         upstreamPool,
			Provider:     cfg.SearchProvider,
			APIKey:       cfg.SearchUpstreamKey,
			BaseURL:      cfg.SearchUpstreamURL,
			UserAgent:    userAgent,
			MaxAttempts:  cfg.UpstreamMaxAttempts,
			AllowPrivate: cfg.AllowPrivateUpstream,
			AuditSink:    auditSink,
		})
	}

	var embedder proxy.Embedder
	if strings.TrimSpace(cfg.UpstreamEmbeddingURL) != "" || len(cfg.UpstreamGatewayURLs) > 0 {
		embedder = proxy.NewEmbeddingClient(proxy.EmbeddingClientConfig{
			Pool:         upstreamPool,
			DefaultModel: cfg.UpstreamEmbeddingModel,
			UserAgent:    userAgent,
			MaxAttempts:  cfg.UpstreamMaxAttempts,
			AllowPrivate: cfg.AllowPrivateUpstream,
			AuditSink:    auditSink,
		})
	}

	var reranker proxy.Reranker
	if strings.TrimSpace(cfg.UpstreamRerankURL) != "" || len(cfg.UpstreamGatewayURLs) > 0 {
		reranker = proxy.NewRerankClient(proxy.RerankClientConfig{
			Pool:         upstreamPool,
			DefaultModel: cfg.UpstreamRerankModel,
			UserAgent:    userAgent,
			MaxAttempts:  cfg.UpstreamMaxAttempts,
			AllowPrivate: cfg.AllowPrivateUpstream,
			AuditSink:    auditSink,
		})
	}

	var kbSvc *kb.Service
	if len(cfg.KBMasterKey) == kb.KEKSize {
		signingKey := cfg.KBSigningPrivKey
		if len(signingKey) == 0 && cfg.DatabaseURL == "" {
			// Dev/no-DB smoke mode: generate an ephemeral signing key pair.
			_, priv, genErr := kb.GenerateSigningKeyPair()
			if genErr != nil {
				return nil, nil, fmt.Errorf("httpapi: generate ephemeral kb signing key: %w", genErr)
			}
			signingKey = priv
		}
		if len(signingKey) == ed25519.PrivateKeySize {
			svc, kbErr := kb.NewService(
				&PGKBRepository{Store: store},
				&EntitlementKBChecker{Entitlement: entSvc},
				kb.Config{
					KEK:        cfg.KBMasterKey,
					SigningKey: signingKey,
					LeaseTTL:   cfg.KBLeaseTTL(),
				},
			)
			if kbErr != nil {
				return nil, nil, fmt.Errorf("httpapi: init kb service: %w", kbErr)
			}
			kbSvc = svc
		}
	}

	authIPLim := limiter.NewBucketLimiter(limiter.Config{
		Rate:    1.0, // 60 req/min sustained per IP
		Burst:   20,
		TTL:     15 * time.Minute,
		MaxKeys: 20000,
	})
	authEmailLim := limiter.NewBucketLimiter(limiter.Config{
		Rate:    0.2, // 12 attempts/min sustained per normalized email
		Burst:   8,
		TTL:     15 * time.Minute,
		MaxKeys: 20000,
	})
	refreshIPLim := limiter.NewBucketLimiter(limiter.Config{
		Rate:    2.0,
		Burst:   30,
		TTL:     15 * time.Minute,
		MaxKeys: 20000,
	})
	redeemLim := limiter.NewBucketLimiter(limiter.Config{
		Rate:    0.2, // 12 attempts/min sustained per user
		Burst:   5,
		TTL:     15 * time.Minute,
		MaxKeys: 20000,
	})
	searchLim := limiter.NewBucketLimiter(limiter.Config{
		Rate:    0.5, // 30 searches/min sustained per user
		Burst:   10,
		TTL:     15 * time.Minute,
		MaxKeys: 20000,
	})
	kbLim := limiter.NewBucketLimiter(limiter.Config{
		Rate:    5.0, // 300 KB diff/lease calls/min sustained per user
		Burst:   30,
		TTL:     15 * time.Minute,
		MaxKeys: 20000,
	})

	sweepCtx, cancelSweeps := context.WithCancel(context.Background())
	authIPLim.StartBackgroundSweep(sweepCtx, 2*time.Minute)
	authEmailLim.StartBackgroundSweep(sweepCtx, 2*time.Minute)
	refreshIPLim.StartBackgroundSweep(sweepCtx, 2*time.Minute)
	redeemLim.StartBackgroundSweep(sweepCtx, 2*time.Minute)
	searchLim.StartBackgroundSweep(sweepCtx, 2*time.Minute)
	kbLim.StartBackgroundSweep(sweepCtx, 2*time.Minute)

	deps := &Dependencies{
		Config:           cfg,
		Store:            store,
		Auth:             authSvc,
		Entitlement:      entSvc,
		Gate:             turnGate,
		ChatProxy:        chatProxy,
		SearchProxy:      searchProxy,
		Embedder:         embedder,
		Reranker:         reranker,
		KB:               kbSvc,
		Audit:            auditWriter,
		Logger:           logger,
		AuthIPLimiter:    authIPLim,
		AuthEmailLimiter: authEmailLim,
		RefreshIPLimiter: refreshIPLim,
		RedeemLimiter:    redeemLim,
		SearchLimiter:    searchLim,
		KBLimiter:        kbLim,
	}

	cleanup := func(ctx context.Context) error {
		cancelSweeps()
		return auditWriter.Close(ctx)
	}
	return deps, cleanup, nil
}

// NewRouter constructs the chi/v5 HTTP router with all public, authenticated, paid,
// KB, and admin routes wired cleanly.
func NewRouter(d *Dependencies) http.Handler {
	if d.AuthIPLimiter == nil {
		d.AuthIPLimiter = limiter.NewBucketLimiter(limiter.Config{Rate: 1.0, Burst: 20})
	}
	if d.AuthEmailLimiter == nil {
		d.AuthEmailLimiter = limiter.NewBucketLimiter(limiter.Config{Rate: 0.2, Burst: 8})
	}
	if d.RefreshIPLimiter == nil {
		d.RefreshIPLimiter = limiter.NewBucketLimiter(limiter.Config{Rate: 2.0, Burst: 30})
	}
	if d.RedeemLimiter == nil {
		d.RedeemLimiter = limiter.NewBucketLimiter(limiter.Config{Rate: 0.2, Burst: 5})
	}
	if d.SearchLimiter == nil {
		d.SearchLimiter = limiter.NewBucketLimiter(limiter.Config{Rate: 0.5, Burst: 10})
	}
	if d.KBLimiter == nil {
		d.KBLimiter = limiter.NewBucketLimiter(limiter.Config{Rate: 5.0, Burst: 30})
	}

	r := chi.NewRouter()
	r.Use(RequestIDMiddleware)
	r.Use(RealIPMiddleware(d.Config.TrustedProxies))
	r.Use(AccessLogMiddleware(d.Logger))
	r.Use(RecovererMiddleware(d.Logger))

	r.NotFound(func(w http.ResponseWriter, req *http.Request) {
		WriteError(w, http.StatusNotFound, RequestIDFromContext(req.Context()), "NOT_FOUND", "接口不存在")
	})
	r.MethodNotAllowed(func(w http.ResponseWriter, req *http.Request) {
		WriteError(w, http.StatusMethodNotAllowed, RequestIDFromContext(req.Context()), "METHOD_NOT_ALLOWED", "不支持的请求方法")
	})

	// Probes (public)
	r.Get("/healthz", d.handleHealthz)
	r.Get("/readyz", d.handleReadyz)

	// API v1
	r.Route("/api/v1", func(v1 chi.Router) {
		// Public auth endpoints
		v1.Post("/auth/register", d.handleRegister)
		v1.Post("/auth/login", d.handleLogin)
		v1.Post("/auth/refresh", d.handleRefresh)

		// Authenticated endpoints (Bearer token required)
		v1.Group(func(authed chi.Router) {
			authed.Use(AuthMiddleware(d.Auth, d.Audit))

			authed.Post("/auth/logout", d.handleLogout)
			authed.Get("/me", d.handleMe)
			authed.Post("/entitlements/redeem", d.handleRedeem)

			// Paid endpoints (Bearer + Active Entitlement)
			authed.Group(func(paid chi.Router) {
				paid.Use(EntitlementMiddleware(d.Entitlement, d.Config.EntitlementRequired, d.Audit))

				paid.Post("/chat/stream", d.handleChatStream)
				paid.Post("/search", d.handleSearch)

				paid.Get("/kb/packs", d.handleKBPacks)
				paid.Get("/kb/packs/{id}/diff", d.handleKBDiff)
				paid.Post("/kb/lease", d.handleKBLease)
			})
		})
	})

	// Internal Admin API
	r.Route("/internal/admin", func(admin chi.Router) {
		admin.Use(AdminAuthMiddleware(d.Config.AdminToken))

		admin.Post("/invites", d.handleAdminCreateInvites)
		admin.Post("/redeem-codes", d.handleAdminCreateRedeemCodes)
		admin.Post("/packs/{id}/publish", d.handleAdminPublishKB)
		admin.Post("/users/{id}/disable", d.handleAdminDisableUser)
		admin.Post("/users/{id}/entitlements", d.handleAdminGrantEntitlement)
	})

	return r
}

func (d *Dependencies) handleHealthz(w http.ResponseWriter, r *http.Request) {
	WriteJSON(w, http.StatusOK, RequestIDFromContext(r.Context()), map[string]any{
		"status":  "alive",
		"version": d.Config.Version,
	})
}

func (d *Dependencies) handleReadyz(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())
	if strings.TrimSpace(d.Config.DatabaseURL) == "" {
		WriteJSON(w, http.StatusOK, reqID, map[string]any{
			"db": "not_configured",
		})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
	defer cancel()
	if err := d.Store.Ping(ctx); err != nil {
		WriteError(w, http.StatusServiceUnavailable, reqID, "SERVICE_UNAVAILABLE", "数据库暂不可用")
		return
	}
	WriteJSON(w, http.StatusOK, reqID, map[string]any{
		"db": "ok",
	})
}

func writeRateLimited(w http.ResponseWriter, reqID string, retryAfter time.Duration) {
	secs := int(math.Ceil(retryAfter.Seconds()))
	if secs < 1 {
		secs = 1
	}
	w.Header().Set("Retry-After", strconv.Itoa(secs))
	WriteError(w, http.StatusTooManyRequests, reqID, "RATE_LIMITED", "请求过于频繁，请稍后重试")
}

func (d *Dependencies) handleRegister(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())
	clientIP := ClientIPFromContext(r.Context()).String()
	if clientIP == "" {
		clientIP = "unknown"
	}

	if ok, retry := d.AuthIPLimiter.AllowWithRetry("reg:ip:" + clientIP); !ok {
		writeRateLimited(w, reqID, retry)
		return
	}

	var body struct {
		Email      string `json:"email"`
		Password   string `json:"password"`
		InviteCode string `json:"invite_code"`
	}
	if status, code, msg, ok := DecodeJSON(w, r, maxBodySmall, &body); !ok {
		WriteError(w, status, reqID, code, msg)
		return
	}

	if norm, err := auth.NormalizeEmail(body.Email); err == nil {
		if ok, retry := d.AuthEmailLimiter.AllowWithRetry("reg:email:" + norm); !ok {
			writeRateLimited(w, reqID, retry)
			return
		}
	}

	res, err := d.Auth.Register(r.Context(), auth.RegisterRequest{
		Email:      body.Email,
		Password:   body.Password,
		InviteCode: body.InviteCode,
		ClientIP:   clientIP,
		UserAgent:  r.UserAgent(),
	})
	if err != nil {
		switch {
		case errors.Is(err, auth.ErrInvalidInvite):
			code := "INVITE_INVALID"
			msg := "邀请码无效或已过期"
			if strings.TrimSpace(body.InviteCode) == "" {
				code = "INVITE_REQUIRED"
				msg = "当前为邀请制注册，请填写邀请码"
			}
			WriteError(w, http.StatusForbidden, reqID, code, msg)
		case errors.Is(err, auth.ErrInvalidEmail):
			WriteError(w, http.StatusBadRequest, reqID, "INVALID_EMAIL", "邮箱格式不正确")
		case errors.Is(err, auth.ErrWeakPassword):
			WriteError(w, http.StatusBadRequest, reqID, "WEAK_PASSWORD", "密码长度需在 8 到 128 个字符之间")
		case errors.Is(err, auth.ErrEmailExists):
			WriteError(w, http.StatusConflict, reqID, "EMAIL_EXISTS", "该邮箱已注册")
		default:
			WriteError(w, http.StatusInternalServerError, reqID, "INTERNAL_ERROR", "注册失败，请稍后重试")
		}
		return
	}

	WriteJSON(w, http.StatusCreated, reqID, map[string]any{
		"access_token":  res.AccessToken,
		"refresh_token": res.RefreshToken,
		"expires_in":    int(d.Config.AccessTokenTTL.Seconds()),
		"user_id":       res.User.ID,
		"email":         res.User.Email,
	})
}

func (d *Dependencies) handleLogin(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())
	clientIP := ClientIPFromContext(r.Context()).String()
	if clientIP == "" {
		clientIP = "unknown"
	}

	if ok, retry := d.AuthIPLimiter.AllowWithRetry("login:ip:" + clientIP); !ok {
		writeRateLimited(w, reqID, retry)
		return
	}

	var body struct {
		Email    string `json:"email"`
		Password string `json:"password"`
	}
	if status, code, msg, ok := DecodeJSON(w, r, maxBodySmall, &body); !ok {
		WriteError(w, status, reqID, code, msg)
		return
	}

	// Rate limit by normalized email (strips "+tag" to close audit P0 bypass).
	if norm, err := auth.NormalizeEmail(body.Email); err == nil {
		if ok, retry := d.AuthEmailLimiter.AllowWithRetry("login:email:" + norm); !ok {
			writeRateLimited(w, reqID, retry)
			return
		}
	}

	res, err := d.Auth.Login(r.Context(), body.Email, body.Password)
	if err != nil {
		switch {
		case errors.Is(err, auth.ErrInvalidCredentials):
			if d.Audit != nil {
				d.Audit.Enqueue(pg.AuditEvent{
					Action:   "auth.login",
					Target:   r.URL.Path,
					Decision: "deny",
					Reason:   "invalid_credentials",
					ReqID:    reqID,
				}, clientIP)
			}
			WriteError(w, http.StatusUnauthorized, reqID, "INVALID_CREDENTIALS", "邮箱或密码错误")
		case errors.Is(err, auth.ErrUserDisabled):
			if d.Audit != nil {
				d.Audit.Enqueue(pg.AuditEvent{
					Action:   "auth.login",
					Target:   r.URL.Path,
					Decision: "deny",
					Reason:   "user_disabled",
					ReqID:    reqID,
				}, clientIP)
			}
			WriteError(w, http.StatusForbidden, reqID, "USER_DISABLED", "账号已被停用")
		default:
			WriteError(w, http.StatusInternalServerError, reqID, "INTERNAL_ERROR", "登录失败，请稍后重试")
		}
		return
	}

	WriteJSON(w, http.StatusOK, reqID, map[string]any{
		"access_token":  res.AccessToken,
		"refresh_token": res.RefreshToken,
		"expires_in":    int(d.Config.AccessTokenTTL.Seconds()),
		"user_id":       res.User.ID,
		"email":         res.User.Email,
	})
}

func (d *Dependencies) handleRefresh(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())
	clientIP := ClientIPFromContext(r.Context()).String()
	if clientIP == "" {
		clientIP = "unknown"
	}

	if ok, retry := d.RefreshIPLimiter.AllowWithRetry("refresh:ip:" + clientIP); !ok {
		writeRateLimited(w, reqID, retry)
		return
	}

	var body struct {
		RefreshToken string `json:"refresh_token"`
	}
	if status, code, msg, ok := DecodeJSON(w, r, maxBodySmall, &body); !ok {
		WriteError(w, status, reqID, code, msg)
		return
	}

	res, err := d.Auth.Refresh(r.Context(), body.RefreshToken)
	if err != nil {
		switch {
		case errors.Is(err, auth.ErrTokenReused):
			if d.Audit != nil {
				d.Audit.Enqueue(pg.AuditEvent{
					Action:   "auth.refresh",
					Target:   r.URL.Path,
					Decision: "deny",
					Reason:   "token_reused",
					ReqID:    reqID,
				}, clientIP)
			}
			WriteError(w, http.StatusUnauthorized, reqID, "TOKEN_REUSED", "刷新令牌异常复用，会话已全部吊销，请重新登录")
		case errors.Is(err, auth.ErrTokenExpired):
			WriteError(w, http.StatusUnauthorized, reqID, "TOKEN_EXPIRED", "刷新令牌已过期，请重新登录")
		case errors.Is(err, auth.ErrUserDisabled):
			WriteError(w, http.StatusForbidden, reqID, "USER_DISABLED", "账号已被停用")
		case errors.Is(err, auth.ErrUnauthorized):
			WriteError(w, http.StatusUnauthorized, reqID, "UNAUTHORIZED", "刷新令牌无效")
		default:
			WriteError(w, http.StatusInternalServerError, reqID, "INTERNAL_ERROR", "令牌刷新失败")
		}
		return
	}

	WriteJSON(w, http.StatusOK, reqID, map[string]any{
		"access_token":  res.AccessToken,
		"refresh_token": res.RefreshToken,
		"expires_in":    int(d.Config.AccessTokenTTL.Seconds()),
	})
}

func (d *Dependencies) handleLogout(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())
	tok, _ := auth.ExtractBearerToken(r.Header.Get("Authorization"))
	if err := d.Auth.Logout(r.Context(), tok); err != nil {
		WriteError(w, http.StatusInternalServerError, reqID, "INTERNAL_ERROR", "登出失败")
		return
	}
	WriteJSON(w, http.StatusOK, reqID, map[string]any{
		"revoked": true,
	})
}

func (d *Dependencies) handleMe(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())
	sess, _ := SessionFromContext(r.Context())

	entInfo := map[string]any{
		"active":     false,
		"plan_code":  "",
		"expires_at": nil,
	}
	ent, err := d.Store.GetActiveEntitlement(r.Context(), sess.UserID, time.Now().UTC())
	if err == nil && ent != nil {
		entInfo["active"] = true
		entInfo["plan_code"] = ent.PlanCode
		entInfo["expires_at"] = ent.ExpiresAt.UTC().Format(time.RFC3339)
	} else if err != nil && !errors.Is(err, pg.ErrNotFound) {
		WriteError(w, http.StatusInternalServerError, reqID, "INTERNAL_ERROR", "读取账号信息失败")
		return
	}

	allowedModels := d.Entitlement.AllowedModels()
	if allowedModels == nil {
		allowedModels = []string{}
	}

	kbPacks := []kb.PackSummary{}
	if d.KB != nil {
		if list, listErr := d.KB.ListPacks(r.Context()); listErr == nil && list != nil {
			kbPacks = list
		}
	}

	WriteJSON(w, http.StatusOK, reqID, map[string]any{
		"user_id":        sess.UserID,
		"email":          sess.Email,
		"entitlement":    entInfo,
		"allowed_models": allowedModels,
		"kb_packs":       kbPacks,
	})
}

func (d *Dependencies) handleRedeem(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())
	sess, _ := SessionFromContext(r.Context())

	if ok, retry := d.RedeemLimiter.AllowWithRetry("redeem:uid:" + sess.UserID); !ok {
		writeRateLimited(w, reqID, retry)
		return
	}

	var body struct {
		Code string `json:"code"`
	}
	if status, code, msg, ok := DecodeJSON(w, r, maxBodySmall, &body); !ok {
		WriteError(w, status, reqID, code, msg)
		return
	}

	ent, err := d.Entitlement.Redeem(r.Context(), sess.UserID, body.Code)
	if err != nil {
		switch {
		case errors.Is(err, entitlement.ErrInvalidRedeemCode):
			WriteError(w, http.StatusBadRequest, reqID, "INVALID_REDEEM_CODE", "兑换码无效、已使用或已过期")
		case errors.Is(err, pg.ErrUserDisabled):
			WriteError(w, http.StatusForbidden, reqID, "USER_DISABLED", "账号已被停用")
		default:
			WriteError(w, http.StatusInternalServerError, reqID, "INTERNAL_ERROR", "兑换失败，请稍后重试")
		}
		return
	}

	WriteJSON(w, http.StatusOK, reqID, map[string]any{
		"plan_code":  ent.PlanCode,
		"starts_at":  ent.StartsAt.UTC().Format(time.RFC3339),
		"expires_at": ent.ExpiresAt.UTC().Format(time.RFC3339),
	})
}

func (d *Dependencies) handleChatStream(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())
	sess, _ := SessionFromContext(r.Context())

	var chatReq proxy.ChatRequest
	if status, code, msg, ok := DecodeJSON(w, r, maxBodyChat, &chatReq); !ok {
		WriteError(w, status, reqID, code, msg)
		return
	}
	if verr := chatReq.Validate(); verr != nil {
		WriteError(w, verr.Status, reqID, verr.Code, verr.Message)
		return
	}

	// 1. Enforce server-side model allowlist.
	if err := d.Entitlement.CheckModel(chatReq.Model); err != nil {
		if d.Audit != nil {
			d.Audit.Enqueue(pg.AuditEvent{
				UserID:   sess.UserID,
				Action:   "chat.stream",
				Target:   chatReq.Model,
				Decision: "deny",
				Reason:   "model_not_allowed",
				ReqID:    reqID,
			}, "")
		}
		WriteError(w, http.StatusForbidden, reqID, "MODEL_NOT_ALLOWED", "当前套餐不支持该模型")
		return
	}

	// 2. Enforce MAX_INPUT_TOKENS with accurate tool metadata & CJK weighting.
	estTokens := estimateChatRequestTokens(chatReq)
	if chatReq.EstimatedInputTokens > estTokens {
		estTokens = chatReq.EstimatedInputTokens
	}
	if d.Config.MaxInputTokens > 0 && estTokens > d.Config.MaxInputTokens {
		if d.Audit != nil {
			d.Audit.Enqueue(pg.AuditEvent{
				UserID:   sess.UserID,
				Action:   "chat.stream",
				Target:   chatReq.Model,
				Decision: "deny",
				Reason:   "input_too_large",
				ReqID:    reqID,
			}, "")
		}
		WriteError(w, http.StatusBadRequest, reqID, "INPUT_TOO_LARGE", "输入内容超出单次上下文上限，请精简后重试")
		return
	}

	// 3. Acquire per-(user, turn) & global concurrency gate.
	permit, err := d.Gate.Acquire(r.Context(), sess.UserID, chatReq.TurnID)
	if err != nil {
		if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
			return
		}
		reason := "rate_limited"
		msg := "请求并发受限，请稍后重试"
		switch {
		case errors.Is(err, gate.ErrTurnInFlight):
			reason = "turn_in_flight"
			msg = "当前对话轮次正在处理中，请勿重复提交"
		case errors.Is(err, gate.ErrUserInFlight):
			reason = "user_in_flight"
			msg = "您已有对话正在生成，请等待完成后再发送"
		case errors.Is(err, gate.ErrServerBusy):
			reason = "server_busy"
			msg = "当前服务繁忙，请稍后重试"
		}
		if d.Audit != nil {
			d.Audit.Enqueue(pg.AuditEvent{
				UserID:   sess.UserID,
				Action:   "chat.stream",
				Target:   chatReq.Model,
				Decision: "deny",
				Reason:   reason,
				ReqID:    reqID,
			}, "")
		}
		WriteError(w, http.StatusTooManyRequests, reqID, "RATE_LIMITED", msg)
		return
	}
	defer permit.Release()

	// 4. Proxy SSE stream. Release the TurnGate permit right before emitting
	// the terminal SSE frame (after usage recording completes) so rapid
	// back-to-back rounds or benchmark turns never race into spurious 429s.
	if perr := d.ChatProxy.Stream(r.Context(), w, proxy.StreamParams{
		RequestID:        reqID,
		UserID:           sess.UserID,
		Request:          chatReq,
		OnBeforeTerminal: permit.Release,
	}); perr != nil {
		WriteError(w, perr.Status, reqID, perr.Code, perr.Message)
	}
}

func estimateChatRequestTokens(req proxy.ChatRequest) int {
	msgs := make([]accounting.MessageForEstimate, 0, len(req.Messages))
	extraTokens := 0

	for _, raw := range req.Messages {
		var m accounting.MessageForEstimate
		if err := json.Unmarshal(raw, &m); err == nil {
			msgs = append(msgs, m)
			continue
		}
		// Fallback for multimodal array content or non-standard shapes (Anthropic tool_use/tool_result blocks):
		// still count structured fields plus raw JSON text conservatively.
		var rawMap map[string]json.RawMessage
		if err := json.Unmarshal(raw, &rawMap); err == nil {
			var fallback accounting.MessageForEstimate
			if v, ok := rawMap["role"]; ok {
				_ = json.Unmarshal(v, &fallback.Role)
			}
			if v, ok := rawMap["name"]; ok {
				_ = json.Unmarshal(v, &fallback.Name)
			}
			if v, ok := rawMap["tool_call_id"]; ok {
				_ = json.Unmarshal(v, &fallback.ToolCallID)
			}
			if v, ok := rawMap["tool_calls"]; ok {
				_ = json.Unmarshal(v, &fallback.ToolCalls)
			}
			if v, ok := rawMap["content"]; ok {
				fallback.Content = string(v)
			}
			msgs = append(msgs, fallback)
			continue
		}
		extraTokens += accounting.EstimateTextTokens(string(raw))
	}

	total := accounting.EstimateMessagesTokens(msgs) + extraTokens
	if len(req.System) > 0 {
		total += accounting.EstimateTextTokens(string(req.System))
	}
	for _, tool := range req.Tools {
		total += accounting.EstimateTextTokens(string(tool))
	}
	return total
}

func (d *Dependencies) handleSearch(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())
	sess, _ := SessionFromContext(r.Context())

	if ok, retry := d.SearchLimiter.AllowWithRetry("search:uid:" + sess.UserID); !ok {
		writeRateLimited(w, reqID, retry)
		return
	}

	if d.SearchProxy == nil || strings.TrimSpace(d.Config.SearchProvider) == "" {
		WriteError(w, http.StatusServiceUnavailable, reqID, "SEARCH_NOT_CONFIGURED", "托管搜索服务尚未配置")
		return
	}

	var req proxy.SearchRequest
	if status, code, msg, ok := DecodeJSON(w, r, maxBodySmall, &req); !ok {
		WriteError(w, status, reqID, code, msg)
		return
	}

	res, perr := d.SearchProxy.Search(r.Context(), sess.UserID, reqID, req)
	if perr != nil {
		WriteError(w, perr.Status, reqID, perr.Code, perr.Message)
		return
	}
	WriteJSON(w, http.StatusOK, reqID, res)
}

func (d *Dependencies) handleKBPacks(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())
	if d.KB == nil {
		WriteError(w, http.StatusServiceUnavailable, reqID, "KB_NOT_CONFIGURED", "知识包服务尚未配置")
		return
	}
	packs, err := d.KB.ListPacks(r.Context())
	if err != nil {
		WriteError(w, http.StatusInternalServerError, reqID, "INTERNAL_ERROR", "获取知识包列表失败")
		return
	}
	if packs == nil {
		packs = []kb.PackSummary{}
	}
	WriteJSON(w, http.StatusOK, reqID, map[string]any{
		"packs": packs,
	})
}

func (d *Dependencies) handleKBDiff(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())
	sess, _ := SessionFromContext(r.Context())

	if ok, retry := d.KBLimiter.AllowWithRetry("kb:uid:" + sess.UserID); !ok {
		writeRateLimited(w, reqID, retry)
		return
	}

	if d.KB == nil {
		WriteError(w, http.StatusServiceUnavailable, reqID, "KB_NOT_CONFIGURED", "知识包服务尚未配置")
		return
	}

	packID := chi.URLParam(r, "id")
	var since int64
	if rawSince := strings.TrimSpace(r.URL.Query().Get("since")); rawSince != "" {
		parsed, err := strconv.ParseInt(rawSince, 10, 64)
		if err != nil || parsed < 0 {
			WriteError(w, http.StatusBadRequest, reqID, "INVALID_QUERY", "since 参数必须为非负整数")
			return
		}
		since = parsed
	}

	diff, err := d.KB.GetDiff(r.Context(), sess.UserID, packID, since)
	if err != nil {
		writeKBError(w, reqID, err)
		return
	}
	WriteJSON(w, http.StatusOK, reqID, diff)
}

func (d *Dependencies) handleKBLease(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())
	sess, _ := SessionFromContext(r.Context())

	if ok, retry := d.KBLimiter.AllowWithRetry("kb:uid:" + sess.UserID); !ok {
		writeRateLimited(w, reqID, retry)
		return
	}

	if d.KB == nil {
		WriteError(w, http.StatusServiceUnavailable, reqID, "KB_NOT_CONFIGURED", "知识包服务尚未配置")
		return
	}

	var body struct {
		PackID string `json:"pack_id"`
	}
	if status, code, msg, ok := DecodeJSON(w, r, maxBodySmall, &body); !ok {
		WriteError(w, status, reqID, code, msg)
		return
	}

	lease, err := d.KB.IssueLease(r.Context(), sess.UserID, body.PackID)
	if err != nil {
		writeKBError(w, reqID, err)
		return
	}
	WriteJSON(w, http.StatusOK, reqID, lease)
}

func writeKBError(w http.ResponseWriter, reqID string, err error) {
	switch {
	case errors.Is(err, kb.ErrEntitlementExpired):
		WriteError(w, http.StatusForbidden, reqID, "ENTITLEMENT_EXPIRED", "当前账号未开通套餐或套餐已过期")
	case errors.Is(err, kb.ErrPackNotFound):
		WriteError(w, http.StatusNotFound, reqID, "PACK_NOT_FOUND", "知识包不存在")
	case errors.Is(err, kb.ErrPackInactive):
		WriteError(w, http.StatusNotFound, reqID, "PACK_INACTIVE", "知识包已下线")
	case errors.Is(err, kb.ErrInvalidInput):
		WriteError(w, http.StatusBadRequest, reqID, "INVALID_INPUT", "请求参数无效")
	default:
		WriteError(w, http.StatusInternalServerError, reqID, "INTERNAL_ERROR", "知识包服务异常")
	}
}

func randomHexString(numBytes int) (string, error) {
	b := make([]byte, numBytes)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}

func (d *Dependencies) handleAdminCreateInvites(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())

	var body struct {
		Batch     string `json:"batch"`
		Count     int    `json:"count"`
		MaxUses   int    `json:"max_uses"`
		ValidDays int    `json:"valid_days"`
		IssuedBy  string `json:"issued_by"`
		Note      string `json:"note"`
	}
	if status, code, msg, ok := DecodeJSON(w, r, maxBodySmall, &body); !ok {
		WriteError(w, status, reqID, code, msg)
		return
	}

	if body.Count <= 0 {
		body.Count = 1
	}
	if body.Count > 500 {
		WriteError(w, http.StatusBadRequest, reqID, "INVALID_INPUT", "单次最多生成 500 个邀请码")
		return
	}
	if body.MaxUses <= 0 {
		body.MaxUses = 1
	}
	if body.MaxUses > 1000 {
		WriteError(w, http.StatusBadRequest, reqID, "INVALID_INPUT", "max_uses 超过上限")
		return
	}
	if strings.TrimSpace(body.Batch) == "" {
		body.Batch = "admin"
	}
	if strings.TrimSpace(body.IssuedBy) == "" {
		body.IssuedBy = "admin"
	}
	if body.ValidDays <= 0 {
		body.ValidDays = 30
	}

	exp := time.Now().UTC().Add(time.Duration(body.ValidDays) * 24 * time.Hour)
	codes := make([]string, 0, body.Count)
	for i := 0; i < body.Count; i++ {
		suffix, err := randomHexString(8)
		if err != nil {
			WriteError(w, http.StatusInternalServerError, reqID, "INTERNAL_ERROR", "生成邀请码失败")
			return
		}
		plain := "ynau-" + suffix
		if err := d.Store.InsertInviteCode(r.Context(), auth.HashToken(plain), body.Batch, body.IssuedBy, &exp, body.MaxUses, body.Note); err != nil {
			WriteError(w, http.StatusInternalServerError, reqID, "INTERNAL_ERROR", "写入邀请码失败")
			return
		}
		codes = append(codes, plain)
	}

	WriteJSON(w, http.StatusCreated, reqID, map[string]any{
		"batch":      body.Batch,
		"count":      len(codes),
		"max_uses":   body.MaxUses,
		"expires_at": exp.Format(time.RFC3339),
		"codes":      codes,
	})
}

func (d *Dependencies) handleAdminCreateRedeemCodes(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())

	var body struct {
		PlanCode      string `json:"plan_code"`
		ValidDays     int    `json:"valid_days"`
		Count         int    `json:"count"`
		Batch         string `json:"batch"`
		IssuedBy      string `json:"issued_by"`
		ExpiresInDays int    `json:"expires_in_days"`
	}
	if status, code, msg, ok := DecodeJSON(w, r, maxBodySmall, &body); !ok {
		WriteError(w, status, reqID, code, msg)
		return
	}

	if strings.TrimSpace(body.PlanCode) == "" {
		body.PlanCode = "plan_30d"
	}
	if body.ValidDays <= 0 {
		body.ValidDays = 30
	}
	if body.Count <= 0 {
		body.Count = 1
	}
	if body.Count > 500 {
		WriteError(w, http.StatusBadRequest, reqID, "INVALID_INPUT", "单次最多生成 500 个兑换码")
		return
	}
	if strings.TrimSpace(body.Batch) == "" {
		body.Batch = "admin"
	}
	if strings.TrimSpace(body.IssuedBy) == "" {
		body.IssuedBy = "admin"
	}

	var exp *time.Time
	if body.ExpiresInDays > 0 {
		t := time.Now().UTC().Add(time.Duration(body.ExpiresInDays) * 24 * time.Hour)
		exp = &t
	}

	codes := make([]string, 0, body.Count)
	for i := 0; i < body.Count; i++ {
		rawHex, err := randomHexString(6)
		if err != nil {
			WriteError(w, http.StatusInternalServerError, reqID, "INTERNAL_ERROR", "生成兑换码失败")
			return
		}
		upper := strings.ToUpper(rawHex)
		plain := fmt.Sprintf("YN-%s-%s-%s", upper[0:4], upper[4:8], upper[8:12])
		if err := d.Store.InsertRedeemCode(r.Context(), auth.HashToken(plain), body.PlanCode, body.ValidDays, body.Batch, body.IssuedBy, exp); err != nil {
			WriteError(w, http.StatusInternalServerError, reqID, "INTERNAL_ERROR", "写入兑换码失败")
			return
		}
		codes = append(codes, plain)
	}

	WriteJSON(w, http.StatusCreated, reqID, map[string]any{
		"plan_code":  body.PlanCode,
		"valid_days": body.ValidDays,
		"batch":      body.Batch,
		"count":      len(codes),
		"codes":      codes,
	})
}

func (d *Dependencies) handleAdminPublishKB(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())
	if d.KB == nil {
		WriteError(w, http.StatusServiceUnavailable, reqID, "KB_NOT_CONFIGURED", "知识包加密密钥未配置")
		return
	}

	packID := chi.URLParam(r, "id")
	var body struct {
		Name        string                 `json:"name"`
		Description string                 `json:"description"`
		SchoolScope string                 `json:"school_scope"`
		Entries     []kb.PublishEntryInput `json:"entries"`
	}
	if status, code, msg, ok := DecodeJSON(w, r, maxBodyAdminPublish, &body); !ok {
		WriteError(w, status, reqID, code, msg)
		return
	}

	res, err := d.KB.PublishEntries(r.Context(), packID, body.Name, body.Description, body.SchoolScope, body.Entries)
	if err != nil {
		writeKBError(w, reqID, err)
		return
	}
	WriteJSON(w, http.StatusOK, reqID, res)
}

func (d *Dependencies) handleAdminDisableUser(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())
	userID := strings.TrimSpace(chi.URLParam(r, "id"))
	if userID == "" {
		WriteError(w, http.StatusBadRequest, reqID, "INVALID_INPUT", "user_id 不能为空")
		return
	}
	if err := d.Store.DisableUser(r.Context(), userID); err != nil {
		if errors.Is(err, pg.ErrNotFound) {
			WriteError(w, http.StatusNotFound, reqID, "USER_NOT_FOUND", "用户不存在")
			return
		}
		WriteError(w, http.StatusInternalServerError, reqID, "INTERNAL_ERROR", "停用用户失败")
		return
	}
	WriteJSON(w, http.StatusOK, reqID, map[string]any{
		"user_id":  userID,
		"disabled": true,
	})
}

func (d *Dependencies) handleAdminGrantEntitlement(w http.ResponseWriter, r *http.Request) {
	reqID := RequestIDFromContext(r.Context())
	userID := strings.TrimSpace(chi.URLParam(r, "id"))
	if userID == "" {
		WriteError(w, http.StatusBadRequest, reqID, "INVALID_INPUT", "user_id 不能为空")
		return
	}

	var body struct {
		PlanCode  string `json:"plan_code"`
		ValidDays int    `json:"valid_days"`
	}
	if status, code, msg, ok := DecodeJSON(w, r, maxBodySmall, &body); !ok {
		WriteError(w, status, reqID, code, msg)
		return
	}
	if strings.TrimSpace(body.PlanCode) == "" {
		body.PlanCode = "plan_30d"
	}
	if body.ValidDays <= 0 {
		WriteError(w, http.StatusBadRequest, reqID, "INVALID_INPUT", "valid_days 必须大于 0")
		return
	}

	ent, err := d.Entitlement.GrantAdmin(r.Context(), userID, body.PlanCode, body.ValidDays)
	if err != nil {
		if errors.Is(err, pg.ErrNotFound) {
			WriteError(w, http.StatusNotFound, reqID, "USER_NOT_FOUND", "用户不存在")
			return
		}
		WriteError(w, http.StatusInternalServerError, reqID, "INTERNAL_ERROR", "授予套餐失败")
		return
	}
	WriteJSON(w, http.StatusCreated, reqID, map[string]any{
		"id":         ent.ID,
		"user_id":    ent.UserID,
		"plan_code":  ent.PlanCode,
		"starts_at":  ent.StartsAt.UTC().Format(time.RFC3339),
		"expires_at": ent.ExpiresAt.UTC().Format(time.RFC3339),
		"source":     ent.Source,
	})
}
