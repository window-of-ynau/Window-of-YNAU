package config

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/hex"
	"log/slog"
	"strings"
	"testing"
	"time"
)

func mapEnv(m map[string]string) func(string) string {
	return func(k string) string {
		return m[k]
	}
}

func TestLoadFromEnvDefaultsNoDB(t *testing.T) {
	cfg, err := LoadFromEnv(mapEnv(nil))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if cfg.BindAddr != "127.0.0.1:8080" {
		t.Fatalf("BindAddr = %q, want 127.0.0.1:8080", cfg.BindAddr)
	}
	if cfg.Version != DefaultVersion {
		t.Fatalf("Version = %q, want %q", cfg.Version, DefaultVersion)
	}
	if !cfg.InviteRequired || !cfg.EntitlementRequired {
		t.Fatalf("expected InviteRequired and EntitlementRequired to default true")
	}
	if cfg.ConcurrencyLimit != 50 || cfg.ConcurrencyQueueMS != 5000 || cfg.MaxInputTokens != 32000 {
		t.Fatalf("unexpected concurrency/token defaults: %+v", cfg)
	}
	if cfg.UpstreamConnectTimeout != 10*time.Second ||
		cfg.UpstreamFirstEventTimeout != 90*time.Second ||
		cfg.UpstreamIdleTimeout != 30*time.Second ||
		cfg.SSEHeartbeatInterval != 15*time.Second {
		t.Fatalf("unexpected timeout defaults")
	}
	if cfg.UsageSamplePercent != 1 {
		t.Fatalf("UsageSamplePercent = %d, want 1", cfg.UsageSamplePercent)
	}
	if cfg.AccessTokenTTL != time.Hour || cfg.RefreshTokenTTL != 30*24*time.Hour {
		t.Fatalf("unexpected token TTL defaults")
	}
	if cfg.KBLeaseTTLHours != 48 || cfg.KBLeaseTTL() != 48*time.Hour {
		t.Fatalf("KBLeaseTTLHours = %d, want 48", cfg.KBLeaseTTLHours)
	}
	if len(cfg.KBMasterKey) != 32 || !cfg.KBMasterKeyEphemeral {
		t.Fatalf("expected ephemeral 32-byte KB master key in no-DB mode")
	}
}

func TestSampleSaltValidation(t *testing.T) {
	validSalt := "4f3a9c1e7b2d8065af19c4e3b7d2508f6a1c9e4d3b7f2058c6a92e1d4b7f3085"

	cases := []struct {
		name    string
		env     map[string]string
		wantErr bool
	}{
		{
			name: "missing salt with DB and sampling > 0",
			env: map[string]string{
				"DATABASE_URL":         "postgres://u:p@localhost:5432/db",
				"USAGE_SAMPLE_PERCENT": "1",
			},
			wantErr: true,
		},
		{
			name: "missing salt allowed when sampling == 0",
			env: map[string]string{
				"DATABASE_URL":         "postgres://u:p@localhost:5432/db",
				"USAGE_SAMPLE_PERCENT": "0",
			},
			wantErr: false,
		},
		{
			name: "short salt rejected",
			env: map[string]string{
				"DATABASE_URL":       "postgres://u:p@localhost:5432/db",
				"YUNONG_SAMPLE_SALT": "short-salt-12345",
			},
			wantErr: true,
		},
		{
			name: "sequential digits rejected",
			env: map[string]string{
				"DATABASE_URL":       "postgres://u:p@localhost:5432/db",
				"YUNONG_SAMPLE_SALT": "prefix-0123456789-random-9f8e7d6c5b4a",
			},
			wantErr: true,
		},
		{
			name: "sequential alpha rejected",
			env: map[string]string{
				"DATABASE_URL":       "postgres://u:p@localhost:5432/db",
				"YUNONG_SAMPLE_SALT": "x9k2-ABCDEFGHIJ-m4n7p8q1r3s5t6u",
			},
			wantErr: true,
		},
		{
			name: "repeated char rejected",
			env: map[string]string{
				"DATABASE_URL":       "postgres://u:p@localhost:5432/db",
				"YUNONG_SAMPLE_SALT": strings.Repeat("a", 64),
			},
			wantErr: true,
		},
		{
			name: "low entropy repeating 4-char cycle rejected",
			env: map[string]string{
				"DATABASE_URL":       "postgres://u:p@localhost:5432/db",
				"YUNONG_SAMPLE_SALT": strings.Repeat("a1b2", 16),
			},
			wantErr: true,
		},
		{
			name: "strong hex salt accepted",
			env: map[string]string{
				"DATABASE_URL":       "postgres://u:p@localhost:5432/db",
				"YUNONG_SAMPLE_SALT": validSalt,
			},
			wantErr: false,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			cfg, err := LoadFromEnv(mapEnv(tc.env))
			if tc.wantErr && err == nil {
				t.Fatalf("expected error, got nil")
			}
			if !tc.wantErr && err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if !tc.wantErr && tc.env["DATABASE_URL"] != "" && cfg.KBMasterKeyEphemeral {
				t.Fatalf("must NOT auto-generate ephemeral KB master key when DATABASE_URL is set")
			}
		})
	}
}

func TestAllowedModelsAndWildcards(t *testing.T) {
	cfg, err := LoadFromEnv(mapEnv(map[string]string{
		"ALLOWED_MODELS": "deepseek-chat, deepseek-reasoner, mock-*, gpt-4o-*",
	}))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	allow := []string{"deepseek-chat", "deepseek-reasoner", "mock-ok", "mock-500", "gpt-4o-mini"}
	for _, m := range allow {
		if !cfg.IsModelAllowed(m) {
			t.Errorf("expected model %q to be allowed", m)
		}
	}
	deny := []string{"", "   ", "deepseek-v3", "claude-3-opus", "mock", "gpt-4o", "deepseek-chat\n"}
	for _, m := range deny {
		if cfg.IsModelAllowed(m) {
			t.Errorf("expected model %q to be denied", m)
		}
	}

	// Empty allowlist fails closed by default.
	emptyCfg, err := LoadFromEnv(mapEnv(nil))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if emptyCfg.IsModelAllowed("deepseek-chat") {
		t.Errorf("empty allowlist must fail closed")
	}

	// Wildcard "*" or YUNONG_ALLOW_ANY_MODEL=true allows any valid non-empty model.
	anyCfg, err := LoadFromEnv(mapEnv(map[string]string{"ALLOWED_MODELS": "*"}))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if !anyCfg.IsModelAllowed("anything-v1") || anyCfg.IsModelAllowed("") {
		t.Errorf("star allowlist mismatch")
	}
}

func TestKBKeysAndLeaseClamping(t *testing.T) {
	keyBytes := make([]byte, 32)
	for i := range keyBytes {
		keyBytes[i] = byte(i + 1)
	}
	seed := make([]byte, ed25519.SeedSize)
	for i := range seed {
		seed[i] = byte(255 - i)
	}

	// Hex master key + seed signing key + low lease clamp.
	cfgLow, err := LoadFromEnv(mapEnv(map[string]string{
		"KB_MASTER_KEY":          hex.EncodeToString(keyBytes),
		"KB_SIGNING_PRIVATE_KEY": base64.StdEncoding.EncodeToString(seed),
		"KB_LEASE_TTL_HOURS":     "4",
	}))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if cfgLow.KBLeaseTTLHours != 24 || cfgLow.KBLeaseTTL() != 24*time.Hour {
		t.Fatalf("expected lease clamped to 24h, got %d", cfgLow.KBLeaseTTLHours)
	}
	if cfgLow.KBMasterKeyEphemeral || len(cfgLow.KBMasterKey) != 32 {
		t.Fatalf("expected explicit 32B KB master key")
	}
	if len(cfgLow.KBSigningPrivKey) != ed25519.PrivateKeySize {
		t.Fatalf("expected 64B Ed25519 private key from seed")
	}

	// Base64 master key + high lease clamp.
	cfgHigh, err := LoadFromEnv(mapEnv(map[string]string{
		"KB_MASTER_KEY":      base64.StdEncoding.EncodeToString(keyBytes),
		"KB_LEASE_TTL_HOURS": "200",
	}))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if cfgHigh.KBLeaseTTLHours != 72 || cfgHigh.KBLeaseTTL() != 72*time.Hour {
		t.Fatalf("expected lease clamped to 72h, got %d", cfgHigh.KBLeaseTTLHours)
	}

	// Bad key length rejected.
	if _, err := LoadFromEnv(mapEnv(map[string]string{"KB_MASTER_KEY": "deadbeef"})); err == nil {
		t.Fatalf("expected error for short KB_MASTER_KEY")
	}
}

func TestUpstreamResolutionAndTrustedProxies(t *testing.T) {
	cfg, err := LoadFromEnv(mapEnv(map[string]string{
		"UPSTREAM_BASE_URL":        "https://api.base.example",
		"UPSTREAM_API_KEY":         "sk-base",
		"UPSTREAM_COMPLETIONS_URL": "https://api.comp.example",
		"UPSTREAM_MESSAGES_KEY":    "sk-anthropic",
		"UPSTREAM_GEMINI_URL":      "https://generativelanguage.googleapis.com",
		"UPSTREAM_GEMINI_KEY":      "AIza-gemini-key",
		"UPSTREAM_EMBEDDING_URL":   "https://embed.example/v1",
		"UPSTREAM_EMBEDDING_KEY":   "sk-embed-key",
		"UPSTREAM_EMBEDDING_MODEL": "text-embedding-v4",
		"UPSTREAM_RERANK_URL":      "https://rerank.example/v1",
		"UPSTREAM_RERANK_KEY":      "sk-rerank-key",
		"UPSTREAM_RERANK_MODEL":    "bge-reranker-v2-m3",
		"TRUSTED_PROXIES":          "127.0.0.1, 10.0.0.0/8, ::1",
		"SEARCH_PROVIDER":          "Tavily",
	}))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	u, k := cfg.ResolveUpstream("openai_completions")
	if u != "https://api.comp.example" || k != "sk-base" {
		t.Fatalf("completions resolve = (%q, %q)", u, k)
	}
	u, k = cfg.ResolveUpstream("anthropic_messages")
	if u != "https://api.base.example" || k != "sk-anthropic" {
		t.Fatalf("messages resolve = (%q, %q)", u, k)
	}
	for _, alias := range []string{"gemini_generate", "gemini", "google_gemini"} {
		u, k = cfg.ResolveUpstream(alias)
		if u != "https://generativelanguage.googleapis.com" || k != "AIza-gemini-key" {
			t.Fatalf("%s resolve = (%q, %q)", alias, u, k)
		}
	}
	if cfg.UpstreamEmbeddingURL != "https://embed.example/v1" ||
		cfg.UpstreamEmbeddingKey != "sk-embed-key" ||
		cfg.UpstreamEmbeddingModel != "text-embedding-v4" {
		t.Fatalf("unexpected embedding config: %+v", cfg)
	}
	if cfg.UpstreamRerankURL != "https://rerank.example/v1" ||
		cfg.UpstreamRerankKey != "sk-rerank-key" ||
		cfg.UpstreamRerankModel != "bge-reranker-v2-m3" {
		t.Fatalf("unexpected rerank config: %+v", cfg)
	}
	if len(cfg.TrustedProxies) != 3 {
		t.Fatalf("TrustedProxies len = %d, want 3", len(cfg.TrustedProxies))
	}
	if cfg.SearchProvider != "tavily" {
		t.Fatalf("SearchProvider = %q, want tavily", cfg.SearchProvider)
	}

	if _, err := LoadFromEnv(mapEnv(map[string]string{"TRUSTED_PROXIES": "not-an-ip"})); err == nil {
		t.Fatalf("expected error for invalid TRUSTED_PROXIES")
	}
	if _, err := LoadFromEnv(mapEnv(map[string]string{"SEARCH_PROVIDER": "unknown"})); err == nil {
		t.Fatalf("expected error for unknown SEARCH_PROVIDER")
	}
}

func TestLogValueRedactsSecrets(t *testing.T) {
	cfg, err := LoadFromEnv(mapEnv(map[string]string{
		"DATABASE_URL":           "postgres://secretuser:secretpass@db:5432/yn",
		"UPSTREAM_API_KEY":       "sk-test-super-secret-key",
		"UPSTREAM_GEMINI_KEY":    "AIza-gemini-secret-999",
		"UPSTREAM_EMBEDDING_KEY": "sk-test-embedding-secret-888",
		"UPSTREAM_RERANK_KEY":    "sk-test-rerank-secret-777",
		"UPSTREAM_GATEWAY_URL":   "http://magpie-a:3425, http://magpie-b:3425",
		"UPSTREAM_GATEWAY_KEY":   "sk-test-gateway-secret-666",
		"ADMIN_TOKEN":            "adm-super-secret",
		"YUNONG_SAMPLE_SALT":     "4f3a9c1e7b2d8065af19c4e3b7d2508f6a1c9e4d3b7f2058c6a92e1d4b7f3085",
		"SEARCH_UPSTREAM_KEY":    "tvly-secret",
	}))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	var buf strings.Builder
	logger := slog.New(slog.NewTextHandler(&buf, nil))
	logger.Info("startup", "cfg", cfg)
	logged := buf.String()
	for _, secret := range []string{
		"secretpass",
		"sk-test-super-secret-key",
		"AIza-gemini-secret-999",
		"sk-test-embedding-secret-888",
		"sk-test-rerank-secret-777",
		"sk-test-gateway-secret-666",
		"adm-super-secret",
		"4f3a9c1e7b2d8065",
		"tvly-secret",
	} {
		if strings.Contains(logged, secret) {
			t.Fatalf("secret %q leaked into slog output: %s", secret, logged)
		}
	}
	if !strings.Contains(logged, "[REDACTED]") {
		t.Fatalf("expected [REDACTED] markers in slog output: %s", logged)
	}
	for _, expected := range []string{
		"upstream_gateway_count=2",
		"upstream_send_session_header=true",
		"upstream_max_attempts=2",
	} {
		if !strings.Contains(logged, expected) {
			t.Fatalf("expected %q in slog output: %s", expected, logged)
		}
	}
}

func TestUpstreamGatewayConfigParsingAndPrecedence(t *testing.T) {
	// Default without gateway.
	emptyCfg, err := LoadFromEnv(mapEnv(nil))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if len(emptyCfg.UpstreamGatewayURLs) != 0 || emptyCfg.UpstreamSendSessionHeader || emptyCfg.UpstreamMaxAttempts != 1 {
		t.Fatalf("unexpected defaults without gateway: urls=%v sendSession=%v maxAttempts=%d",
			emptyCfg.UpstreamGatewayURLs, emptyCfg.UpstreamSendSessionHeader, emptyCfg.UpstreamMaxAttempts)
	}

	// Single gateway URL: SendSessionHeader defaults true, MaxAttempts defaults 1.
	singleCfg, err := LoadFromEnv(mapEnv(map[string]string{
		"UPSTREAM_GATEWAY_URL": " http://magpie:3425 , , ",
		"UPSTREAM_GATEWAY_KEY": "sk-test-gw-1",
	}))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if len(singleCfg.UpstreamGatewayURLs) != 1 || singleCfg.UpstreamGatewayURLs[0] != "http://magpie:3425" {
		t.Fatalf("UpstreamGatewayURLs = %v", singleCfg.UpstreamGatewayURLs)
	}
	if !singleCfg.UpstreamSendSessionHeader {
		t.Fatalf("expected UpstreamSendSessionHeader=true when gateway URL is set")
	}
	if singleCfg.UpstreamMaxAttempts != 1 {
		t.Fatalf("UpstreamMaxAttempts = %d, want 1", singleCfg.UpstreamMaxAttempts)
	}

	// Multi gateway URL: MaxAttempts defaults 2; explicit overrides work.
	multiCfg, err := LoadFromEnv(mapEnv(map[string]string{
		"UPSTREAM_GATEWAY_URL":         "http://magpie-1:3425, http://magpie-2:3425",
		"UPSTREAM_GATEWAY_KEY":         "sk-test-gw-multi",
		"UPSTREAM_BASE_URL":            "https://base.example",
		"UPSTREAM_API_KEY":             "sk-test-base",
		"UPSTREAM_COMPLETIONS_URL":     "https://comp.example",
		"UPSTREAM_MESSAGES_KEY":        "sk-test-msg",
		"UPSTREAM_SEND_SESSION_HEADER": "false",
	}))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if multiCfg.UpstreamSendSessionHeader {
		t.Fatalf("expected explicit UPSTREAM_SEND_SESSION_HEADER=false override")
	}
	if multiCfg.UpstreamMaxAttempts != 2 {
		t.Fatalf("UpstreamMaxAttempts = %d, want 2 for multi-gateway", multiCfg.UpstreamMaxAttempts)
	}

	// Precedence: protocol-specific -> UpstreamBaseURL/APIKey -> UpstreamGatewayURLs[0]/GatewayKey.
	u, k := multiCfg.ResolveUpstream("openai_completions")
	if u != "https://comp.example" || k != "sk-test-base" {
		t.Fatalf("completions resolve = (%q, %q)", u, k)
	}
	u, k = multiCfg.ResolveUpstream("anthropic_messages")
	if u != "https://base.example" || k != "sk-test-msg" {
		t.Fatalf("messages resolve = (%q, %q)", u, k)
	}

	// Gateway-only fallback when neither protocol-specific nor UPSTREAM_BASE_URL is set.
	gwOnly, err := LoadFromEnv(mapEnv(map[string]string{
		"UPSTREAM_GATEWAY_URL":  "http://gw-a:3425,http://gw-b:3425",
		"UPSTREAM_GATEWAY_KEY":  "sk-test-gw-only",
		"UPSTREAM_MAX_ATTEMPTS": "4",
	}))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if gwOnly.UpstreamMaxAttempts != 4 {
		t.Fatalf("UpstreamMaxAttempts = %d, want 4", gwOnly.UpstreamMaxAttempts)
	}
	u, k = gwOnly.ResolveUpstream("gemini_generate")
	if u != "http://gw-a:3425" || k != "sk-test-gw-only" {
		t.Fatalf("gateway fallback resolve = (%q, %q)", u, k)
	}

	// Out-of-range UPSTREAM_MAX_ATTEMPTS rejected.
	if _, err := LoadFromEnv(mapEnv(map[string]string{"UPSTREAM_MAX_ATTEMPTS": "5"})); err == nil {
		t.Fatalf("expected error for UPSTREAM_MAX_ATTEMPTS=5")
	}
	if _, err := LoadFromEnv(mapEnv(map[string]string{"UPSTREAM_MAX_ATTEMPTS": "0"})); err == nil {
		t.Fatalf("expected error for UPSTREAM_MAX_ATTEMPTS=0")
	}
}
