package config

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"net/netip"
	"os"
	"strconv"
	"strings"
	"time"
)

// DefaultVersion may be overridden at build time via -ldflags "-X .../config.DefaultVersion=..."
var DefaultVersion = "2.0.0-go"

const (
	defaultBindAddr               = "127.0.0.1:8080"
	defaultConcurrencyLimit       = 50
	defaultConcurrencyQueueMS     = 5000
	defaultMaxInputTokens         = 32000
	defaultUpstreamConnectSecs    = 10
	defaultUpstreamFirstEventSecs = 90
	defaultUpstreamIdleSecs       = 30
	defaultSSEHeartbeatSecs       = 15
	defaultUsageSamplePercent     = 1
	defaultAccessTokenTTL         = time.Hour
	defaultRefreshTokenTTL        = 30 * 24 * time.Hour
	defaultKBLeaseTTLHours        = 48
	minKBLeaseTTLHours            = 24
	maxKBLeaseTTLHours            = 72
	minSampleSaltLen              = 32
	minSampleSaltDistinctBytes    = 8
	kbMasterKeyLen                = 32
)

// Config holds all runtime settings for the Yunong v2 Go server.
type Config struct {
	BindAddr    string
	DatabaseURL string
	Version     string

	InviteRequired      bool
	EntitlementRequired bool
	AllowedModels       []string
	AllowAnyModel       bool

	ConcurrencyLimit   int
	ConcurrencyQueueMS int
	MaxInputTokens     int

	UpstreamBaseURL           string
	UpstreamAPIKey            string
	UpstreamCompletionsURL    string
	UpstreamCompletionsKey    string
	UpstreamResponsesURL      string
	UpstreamResponsesKey      string
	UpstreamMessagesURL       string
	UpstreamMessagesKey       string
	UpstreamGeminiURL         string
	UpstreamGeminiKey         string
	UpstreamEmbeddingURL      string
	UpstreamEmbeddingKey      string
	UpstreamEmbeddingModel    string
	UpstreamRerankURL         string
	UpstreamRerankKey         string
	UpstreamRerankModel       string
	UpstreamGatewayURLs       []string
	UpstreamGatewayKey        string
	UpstreamSendSessionHeader bool
	UpstreamMaxAttempts       int
	AllowPrivateUpstream      bool

	UpstreamConnectTimeout    time.Duration
	UpstreamFirstEventTimeout time.Duration
	UpstreamIdleTimeout       time.Duration
	SSEHeartbeatInterval      time.Duration

	SearchProvider    string
	SearchUpstreamURL string
	SearchUpstreamKey string

	UsageSamplePercent int
	SampleSalt         string

	TrustedProxies  []netip.Prefix
	AdminToken      string
	AccessTokenTTL  time.Duration
	RefreshTokenTTL time.Duration

	KBMasterKeyHex       string
	KBMasterKey          []byte
	KBMasterKeyEphemeral bool
	KBSigningPrivKeyB64  string
	KBSigningPrivKey     ed25519.PrivateKey
	KBLeaseTTLHours      int
}

// Load reads Config from the process environment.
func Load() (Config, error) {
	return LoadFromEnv(os.Getenv)
}

// LoadFromEnv parses and validates Config using the provided env lookup function.
func LoadFromEnv(getenv func(string) string) (Config, error) {
	if getenv == nil {
		getenv = func(string) string { return "" }
	}
	get := func(key string) string {
		return strings.TrimSpace(getenv(key))
	}

	cfg := Config{
		BindAddr:                  defaultBindAddr,
		Version:                   DefaultVersion,
		InviteRequired:            true,
		EntitlementRequired:       true,
		ConcurrencyLimit:          defaultConcurrencyLimit,
		ConcurrencyQueueMS:        defaultConcurrencyQueueMS,
		MaxInputTokens:            defaultMaxInputTokens,
		UpstreamConnectTimeout:    time.Duration(defaultUpstreamConnectSecs) * time.Second,
		UpstreamFirstEventTimeout: time.Duration(defaultUpstreamFirstEventSecs) * time.Second,
		UpstreamIdleTimeout:       time.Duration(defaultUpstreamIdleSecs) * time.Second,
		SSEHeartbeatInterval:      time.Duration(defaultSSEHeartbeatSecs) * time.Second,
		UsageSamplePercent:        defaultUsageSamplePercent,
		AccessTokenTTL:            defaultAccessTokenTTL,
		RefreshTokenTTL:           defaultRefreshTokenTTL,
		KBLeaseTTLHours:           defaultKBLeaseTTLHours,
	}

	if v := get("YUNONG_BIND"); v != "" {
		cfg.BindAddr = v
	}
	cfg.DatabaseURL = get("DATABASE_URL")
	if v := get("APP_VERSION"); v != "" {
		cfg.Version = v
	}

	var err error
	if cfg.InviteRequired, err = parseBoolEnv(get("YUNONG_INVITE_REQUIRED"), true, "YUNONG_INVITE_REQUIRED"); err != nil {
		return Config{}, err
	}
	if cfg.EntitlementRequired, err = parseBoolEnv(get("ENTITLEMENT_REQUIRED"), true, "ENTITLEMENT_REQUIRED"); err != nil {
		return Config{}, err
	}
	if cfg.AllowAnyModel, err = parseBoolEnv(get("YUNONG_ALLOW_ANY_MODEL"), false, "YUNONG_ALLOW_ANY_MODEL"); err != nil {
		return Config{}, err
	}
	cfg.AllowedModels = parseCSV(get("ALLOWED_MODELS"))

	if cfg.ConcurrencyLimit, err = parseIntEnv(get("CONCURRENCY_LIMIT"), defaultConcurrencyLimit, 1, 100000, "CONCURRENCY_LIMIT"); err != nil {
		return Config{}, err
	}
	if cfg.ConcurrencyQueueMS, err = parseIntEnv(get("CONCURRENCY_QUEUE_MS"), defaultConcurrencyQueueMS, 0, 600000, "CONCURRENCY_QUEUE_MS"); err != nil {
		return Config{}, err
	}
	if cfg.MaxInputTokens, err = parseIntEnv(get("MAX_INPUT_TOKENS"), defaultMaxInputTokens, 1, 10000000, "MAX_INPUT_TOKENS"); err != nil {
		return Config{}, err
	}

	cfg.UpstreamBaseURL = get("UPSTREAM_BASE_URL")
	cfg.UpstreamAPIKey = get("UPSTREAM_API_KEY")
	cfg.UpstreamCompletionsURL = get("UPSTREAM_COMPLETIONS_URL")
	cfg.UpstreamCompletionsKey = get("UPSTREAM_COMPLETIONS_KEY")
	cfg.UpstreamResponsesURL = get("UPSTREAM_RESPONSES_URL")
	cfg.UpstreamResponsesKey = get("UPSTREAM_RESPONSES_KEY")
	cfg.UpstreamMessagesURL = get("UPSTREAM_MESSAGES_URL")
	cfg.UpstreamMessagesKey = get("UPSTREAM_MESSAGES_KEY")
	cfg.UpstreamGeminiURL = get("UPSTREAM_GEMINI_URL")
	cfg.UpstreamGeminiKey = get("UPSTREAM_GEMINI_KEY")
	cfg.UpstreamEmbeddingURL = get("UPSTREAM_EMBEDDING_URL")
	cfg.UpstreamEmbeddingKey = get("UPSTREAM_EMBEDDING_KEY")
	cfg.UpstreamEmbeddingModel = get("UPSTREAM_EMBEDDING_MODEL")
	cfg.UpstreamRerankURL = get("UPSTREAM_RERANK_URL")
	cfg.UpstreamRerankKey = get("UPSTREAM_RERANK_KEY")
	cfg.UpstreamRerankModel = get("UPSTREAM_RERANK_MODEL")
	cfg.UpstreamGatewayURLs = parseCSV(get("UPSTREAM_GATEWAY_URL"))
	cfg.UpstreamGatewayKey = get("UPSTREAM_GATEWAY_KEY")
	if cfg.UpstreamSendSessionHeader, err = parseBoolEnv(get("UPSTREAM_SEND_SESSION_HEADER"), len(cfg.UpstreamGatewayURLs) > 0, "UPSTREAM_SEND_SESSION_HEADER"); err != nil {
		return Config{}, err
	}
	defaultMaxAttempts := 1
	if len(cfg.UpstreamGatewayURLs) > 1 {
		defaultMaxAttempts = 2
	}
	if cfg.UpstreamMaxAttempts, err = parseIntEnv(get("UPSTREAM_MAX_ATTEMPTS"), defaultMaxAttempts, 1, 4, "UPSTREAM_MAX_ATTEMPTS"); err != nil {
		return Config{}, err
	}
	if cfg.AllowPrivateUpstream, err = parseBoolEnv(get("YUNONG_ALLOW_PRIVATE_UPSTREAM"), false, "YUNONG_ALLOW_PRIVATE_UPSTREAM"); err != nil {
		return Config{}, err
	}

	if cfg.UpstreamConnectTimeout, err = parseDurationSecsEnv(get("UPSTREAM_CONNECT_TIMEOUT_SECS"), defaultUpstreamConnectSecs, 1, 300, "UPSTREAM_CONNECT_TIMEOUT_SECS"); err != nil {
		return Config{}, err
	}
	if cfg.UpstreamFirstEventTimeout, err = parseDurationSecsEnv(get("UPSTREAM_FIRST_EVENT_TIMEOUT_SECS"), defaultUpstreamFirstEventSecs, 1, 600, "UPSTREAM_FIRST_EVENT_TIMEOUT_SECS"); err != nil {
		return Config{}, err
	}
	if cfg.UpstreamIdleTimeout, err = parseDurationSecsEnv(get("UPSTREAM_IDLE_TIMEOUT_SECS"), defaultUpstreamIdleSecs, 1, 600, "UPSTREAM_IDLE_TIMEOUT_SECS"); err != nil {
		return Config{}, err
	}
	if cfg.SSEHeartbeatInterval, err = parseDurationSecsEnv(get("SSE_HEARTBEAT_SECS"), defaultSSEHeartbeatSecs, 1, 300, "SSE_HEARTBEAT_SECS"); err != nil {
		return Config{}, err
	}

	cfg.SearchProvider = strings.ToLower(get("SEARCH_PROVIDER"))
	switch cfg.SearchProvider {
	case "", "tavily", "brave", "serper", "mock":
	default:
		return Config{}, fmt.Errorf("config: invalid SEARCH_PROVIDER %q (must be tavily, brave, serper, mock, or empty)", cfg.SearchProvider)
	}
	cfg.SearchUpstreamURL = get("SEARCH_UPSTREAM_URL")
	cfg.SearchUpstreamKey = get("SEARCH_UPSTREAM_KEY")

	if cfg.UsageSamplePercent, err = parseIntEnv(get("USAGE_SAMPLE_PERCENT"), defaultUsageSamplePercent, 0, 100, "USAGE_SAMPLE_PERCENT"); err != nil {
		return Config{}, err
	}
	cfg.SampleSalt = get("YUNONG_SAMPLE_SALT")
	if cfg.UsageSamplePercent > 0 && cfg.DatabaseURL != "" {
		if err := ValidateSampleSalt(cfg.SampleSalt); err != nil {
			return Config{}, fmt.Errorf("config: YUNONG_SAMPLE_SALT invalid: %w", err)
		}
	} else if cfg.SampleSalt != "" {
		if err := ValidateSampleSalt(cfg.SampleSalt); err != nil {
			return Config{}, fmt.Errorf("config: YUNONG_SAMPLE_SALT invalid: %w", err)
		}
	}

	if cfg.TrustedProxies, err = ParseTrustedProxies(get("TRUSTED_PROXIES")); err != nil {
		return Config{}, err
	}
	cfg.AdminToken = get("ADMIN_TOKEN")

	if cfg.AccessTokenTTL, err = parseDurationSecsEnv(get("ACCESS_TOKEN_TTL_SECS"), int(defaultAccessTokenTTL/time.Second), 60, 86400*7, "ACCESS_TOKEN_TTL_SECS"); err != nil {
		return Config{}, err
	}
	if cfg.RefreshTokenTTL, err = parseDurationSecsEnv(get("REFRESH_TOKEN_TTL_SECS"), int(defaultRefreshTokenTTL/time.Second), 300, 86400*365, "REFRESH_TOKEN_TTL_SECS"); err != nil {
		return Config{}, err
	}

	if rawMaster := get("KB_MASTER_KEY"); rawMaster != "" {
		key, err := decode32ByteKey(rawMaster)
		if err != nil {
			return Config{}, fmt.Errorf("config: KB_MASTER_KEY invalid: %w", err)
		}
		cfg.KBMasterKey = key
		cfg.KBMasterKeyHex = hex.EncodeToString(key)
	} else if cfg.DatabaseURL == "" {
		// Ephemeral key ONLY allowed in memory/dev no-DB smoke mode.
		ephemeral := make([]byte, kbMasterKeyLen)
		if _, err := rand.Read(ephemeral); err != nil {
			return Config{}, fmt.Errorf("config: generate ephemeral KB master key: %w", err)
		}
		cfg.KBMasterKey = ephemeral
		cfg.KBMasterKeyHex = hex.EncodeToString(ephemeral)
		cfg.KBMasterKeyEphemeral = true
	}

	if rawSign := get("KB_SIGNING_PRIVATE_KEY"); rawSign != "" {
		priv, err := decodeEd25519PrivateKey(rawSign)
		if err != nil {
			return Config{}, fmt.Errorf("config: KB_SIGNING_PRIVATE_KEY invalid: %w", err)
		}
		cfg.KBSigningPrivKey = priv
		cfg.KBSigningPrivKeyB64 = base64.StdEncoding.EncodeToString(priv)
	}

	if rawLease := get("KB_LEASE_TTL_HOURS"); rawLease != "" {
		hrs, err := strconv.Atoi(rawLease)
		if err != nil {
			return Config{}, fmt.Errorf("config: KB_LEASE_TTL_HOURS must be an integer: %w", err)
		}
		if hrs < minKBLeaseTTLHours {
			hrs = minKBLeaseTTLHours
		} else if hrs > maxKBLeaseTTLHours {
			hrs = maxKBLeaseTTLHours
		}
		cfg.KBLeaseTTLHours = hrs
	}

	return cfg, nil
}

// ConcurrencyQueueTimeout returns the configured gate queue wait duration.
func (c Config) ConcurrencyQueueTimeout() time.Duration {
	return time.Duration(c.ConcurrencyQueueMS) * time.Millisecond
}

// KBLeaseTTL returns the clamped KB DEK lease duration (24h..72h).
func (c Config) KBLeaseTTL() time.Duration {
	hrs := c.KBLeaseTTLHours
	if hrs < minKBLeaseTTLHours {
		hrs = minKBLeaseTTLHours
	} else if hrs > maxKBLeaseTTLHours {
		hrs = maxKBLeaseTTLHours
	}
	return time.Duration(hrs) * time.Hour
}

// IsModelAllowed reports whether the requested model matches the configured allowlist.
func (c Config) IsModelAllowed(model string) bool {
	return MatchAllowedModel(c.AllowedModels, c.AllowAnyModel, model)
}

// MatchAllowedModel checks model against exact entries and trailing-* prefix wildcards.
func MatchAllowedModel(allowed []string, allowAny bool, model string) bool {
	if model == "" || len(model) > 256 {
		return false
	}
	for _, r := range model {
		if r <= 0x20 || r == 0x7f {
			return false
		}
	}
	m := model
	if allowAny {
		return true
	}
	for _, rawPattern := range allowed {
		p := strings.TrimSpace(rawPattern)
		if p == "" {
			continue
		}
		if p == "*" {
			return true
		}
		if strings.HasSuffix(p, "*") {
			prefix := strings.TrimSuffix(p, "*")
			if strings.HasPrefix(m, prefix) {
				return true
			}
			continue
		}
		if m == p {
			return true
		}
	}
	return false
}

func (c Config) firstGatewayURL() string {
	for _, u := range c.UpstreamGatewayURLs {
		if trimmed := strings.TrimSpace(u); trimmed != "" {
			return trimmed
		}
	}
	return ""
}

// ResolveUpstream returns the effective (baseURL, apiKey) pair for the given protocol.
func (c Config) ResolveUpstream(protocol string) (baseURL, apiKey string) {
	gatewayURL := c.firstGatewayURL()
	gatewayKey := c.UpstreamGatewayKey
	switch strings.ToLower(strings.TrimSpace(protocol)) {
	case "openai_completions", "completions":
		baseURL = firstNonEmpty(c.UpstreamCompletionsURL, c.UpstreamBaseURL, gatewayURL)
		apiKey = firstNonEmpty(c.UpstreamCompletionsKey, c.UpstreamAPIKey, gatewayKey)
	case "openai_responses", "responses":
		baseURL = firstNonEmpty(c.UpstreamResponsesURL, c.UpstreamBaseURL, gatewayURL)
		apiKey = firstNonEmpty(c.UpstreamResponsesKey, c.UpstreamAPIKey, gatewayKey)
	case "anthropic_messages", "messages", "anthropic":
		baseURL = firstNonEmpty(c.UpstreamMessagesURL, c.UpstreamBaseURL, gatewayURL)
		apiKey = firstNonEmpty(c.UpstreamMessagesKey, c.UpstreamAPIKey, gatewayKey)
	case "gemini_generate", "gemini", "google_gemini":
		baseURL = firstNonEmpty(c.UpstreamGeminiURL, c.UpstreamBaseURL, gatewayURL)
		apiKey = firstNonEmpty(c.UpstreamGeminiKey, c.UpstreamAPIKey, gatewayKey)
	default:
		baseURL = firstNonEmpty(c.UpstreamBaseURL, gatewayURL)
		apiKey = firstNonEmpty(c.UpstreamAPIKey, gatewayKey)
	}
	return baseURL, apiKey
}

// LogValue implements slog.LogValuer so logging Config never leaks secrets.
func (c Config) LogValue() slog.Value {
	return slog.GroupValue(
		slog.String("bind_addr", c.BindAddr),
		slog.String("version", c.Version),
		slog.Bool("db_configured", c.DatabaseURL != ""),
		slog.Bool("invite_required", c.InviteRequired),
		slog.Bool("entitlement_required", c.EntitlementRequired),
		slog.Int("allowed_models_count", len(c.AllowedModels)),
		slog.Bool("allow_any_model", c.AllowAnyModel),
		slog.Int("concurrency_limit", c.ConcurrencyLimit),
		slog.Int("concurrency_queue_ms", c.ConcurrencyQueueMS),
		slog.Int("max_input_tokens", c.MaxInputTokens),
		slog.Bool("allow_private_upstream", c.AllowPrivateUpstream),
		slog.Bool("upstream_gemini_configured", c.UpstreamGeminiURL != ""),
		slog.String("upstream_gemini_key", redactSecret(c.UpstreamGeminiKey)),
		slog.Bool("upstream_embedding_configured", c.UpstreamEmbeddingURL != ""),
		slog.String("upstream_embedding_model", c.UpstreamEmbeddingModel),
		slog.String("upstream_embedding_key", redactSecret(c.UpstreamEmbeddingKey)),
		slog.Bool("upstream_rerank_configured", c.UpstreamRerankURL != ""),
		slog.String("upstream_rerank_model", c.UpstreamRerankModel),
		slog.String("upstream_rerank_key", redactSecret(c.UpstreamRerankKey)),
		slog.Int("upstream_gateway_count", len(c.UpstreamGatewayURLs)),
		slog.String("upstream_gateway_key", redactSecret(c.UpstreamGatewayKey)),
		slog.Bool("upstream_send_session_header", c.UpstreamSendSessionHeader),
		slog.Int("upstream_max_attempts", c.UpstreamMaxAttempts),
		slog.String("search_provider", c.SearchProvider),
		slog.Int("usage_sample_percent", c.UsageSamplePercent),
		slog.Bool("sample_salt_set", c.SampleSalt != ""),
		slog.Int("trusted_proxies_count", len(c.TrustedProxies)),
		slog.Bool("admin_token_set", c.AdminToken != ""),
		slog.Bool("kb_master_key_set", len(c.KBMasterKey) == kbMasterKeyLen),
		slog.Bool("kb_master_key_ephemeral", c.KBMasterKeyEphemeral),
		slog.Bool("kb_signing_key_set", len(c.KBSigningPrivKey) == ed25519.PrivateKeySize),
		slog.Int("kb_lease_ttl_hours", c.KBLeaseTTLHours),
	)
}

var weakSaltSubstrings = []string{
	"0123456789",
	"9876543210",
	"abcdefghij",
	"jihgfedcba",
	"qwertyuiop",
	"asdfghjkl",
	"changeme",
	"change-me",
	"change_me",
	"placeholder",
	"replace-me",
	"replace_me",
	"your-salt",
	"example-salt",
}

// ValidateSampleSalt enforces length and rejects obvious weak/sequential/repetitive salts.
func ValidateSampleSalt(salt string) error {
	if len(salt) < minSampleSaltLen {
		return fmt.Errorf("must be at least %d bytes (got %d)", minSampleSaltLen, len(salt))
	}
	lower := strings.ToLower(salt)
	for _, weak := range weakSaltSubstrings {
		if strings.Contains(lower, weak) {
			return fmt.Errorf("contains weak or sequential pattern %q", weak)
		}
	}
	distinct := make(map[byte]struct{}, len(salt))
	for i := 0; i < len(salt); i++ {
		distinct[salt[i]] = struct{}{}
	}
	if len(distinct) < minSampleSaltDistinctBytes {
		return fmt.Errorf("too few distinct characters (%d < %d)", len(distinct), minSampleSaltDistinctBytes)
	}
	// Reject short repeating cycles (period 1..4).
	for period := 1; period <= 4; period++ {
		repeating := true
		for i := period; i < len(salt); i++ {
			if salt[i] != salt[i%period] {
				repeating = false
				break
			}
		}
		if repeating {
			return errors.New("must not be a repeating pattern")
		}
	}
	return nil
}

// ParseTrustedProxies parses a comma-separated list of CIDRs or bare IPs into netip.Prefix entries.
func ParseTrustedProxies(raw string) ([]netip.Prefix, error) {
	items := parseCSV(raw)
	if len(items) == 0 {
		return nil, nil
	}
	out := make([]netip.Prefix, 0, len(items))
	for _, item := range items {
		if strings.Contains(item, "/") {
			pfx, err := netip.ParsePrefix(item)
			if err != nil {
				return nil, fmt.Errorf("config: invalid TRUSTED_PROXIES CIDR %q: %w", item, err)
			}
			out = append(out, pfx.Masked())
			continue
		}
		addr, err := netip.ParseAddr(item)
		if err != nil {
			return nil, fmt.Errorf("config: invalid TRUSTED_PROXIES IP %q: %w", item, err)
		}
		addr = addr.Unmap()
		out = append(out, netip.PrefixFrom(addr, addr.BitLen()))
	}
	return out, nil
}

func decode32ByteKey(raw string) ([]byte, error) {
	s := strings.TrimSpace(raw)
	if len(s) == 64 {
		if b, err := hex.DecodeString(s); err == nil && len(b) == kbMasterKeyLen {
			return b, nil
		}
	}
	for _, enc := range []*base64.Encoding{
		base64.StdEncoding,
		base64.RawStdEncoding,
		base64.URLEncoding,
		base64.RawURLEncoding,
	} {
		if b, err := enc.DecodeString(s); err == nil && len(b) == kbMasterKeyLen {
			return b, nil
		}
	}
	return nil, errors.New("must decode (hex or base64) to exactly 32 bytes")
}

func decodeEd25519PrivateKey(raw string) (ed25519.PrivateKey, error) {
	s := strings.TrimSpace(raw)
	var b []byte
	var ok bool
	if len(s) == 64 || len(s) == 128 {
		if decoded, err := hex.DecodeString(s); err == nil {
			b = decoded
			ok = true
		}
	}
	if !ok {
		for _, enc := range []*base64.Encoding{
			base64.StdEncoding,
			base64.RawStdEncoding,
			base64.URLEncoding,
			base64.RawURLEncoding,
		} {
			if decoded, err := enc.DecodeString(s); err == nil {
				b = decoded
				ok = true
				break
			}
		}
	}
	if !ok {
		return nil, errors.New("must be valid base64 or hex")
	}
	switch len(b) {
	case ed25519.SeedSize:
		return ed25519.NewKeyFromSeed(b), nil
	case ed25519.PrivateKeySize:
		return ed25519.PrivateKey(b), nil
	default:
		return nil, fmt.Errorf("must decode to %d-byte seed or %d-byte private key (got %d)", ed25519.SeedSize, ed25519.PrivateKeySize, len(b))
	}
}

func parseBoolEnv(val string, def bool, name string) (bool, error) {
	if val == "" {
		return def, nil
	}
	switch strings.ToLower(val) {
	case "1", "true", "t", "yes", "y", "on":
		return true, nil
	case "0", "false", "f", "no", "n", "off":
		return false, nil
	default:
		return false, fmt.Errorf("config: invalid boolean %s=%q", name, val)
	}
}

func parseIntEnv(val string, def, minVal, maxVal int, name string) (int, error) {
	if val == "" {
		return def, nil
	}
	n, err := strconv.Atoi(val)
	if err != nil {
		return 0, fmt.Errorf("config: invalid integer %s=%q: %w", name, val, err)
	}
	if n < minVal || n > maxVal {
		return 0, fmt.Errorf("config: %s=%d out of range [%d, %d]", name, n, minVal, maxVal)
	}
	return n, nil
}

func parseDurationSecsEnv(val string, defSecs, minSecs, maxSecs int, name string) (time.Duration, error) {
	secs, err := parseIntEnv(val, defSecs, minSecs, maxSecs, name)
	if err != nil {
		return 0, err
	}
	return time.Duration(secs) * time.Second, nil
}

func parseCSV(raw string) []string {
	if raw == "" {
		return nil
	}
	parts := strings.Split(raw, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if trimmed := strings.TrimSpace(p); trimmed != "" {
			out = append(out, trimmed)
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if v != "" {
			return v
		}
	}
	return ""
}

func redactSecret(s string) string {
	if strings.TrimSpace(s) == "" {
		return ""
	}
	return "[REDACTED]"
}
