package auth

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/pg"
)

// Sentinel errors returned by auth.Service.
var (
	ErrInvalidEmail       = errors.New("auth: invalid email")
	ErrWeakPassword       = errors.New("auth: password must be 8..128 bytes")
	ErrInvalidInvite      = errors.New("auth: invalid invite code")
	ErrEmailExists        = errors.New("auth: email already registered")
	ErrInvalidCredentials = errors.New("auth: invalid email or password")
	ErrUnauthorized       = errors.New("auth: unauthorized")
	ErrTokenExpired       = errors.New("auth: token expired")
	ErrTokenReused        = errors.New("auth: refresh token reused")
	ErrUserDisabled       = errors.New("auth: user disabled")
)

// NormalizeEmail trims, lowercases, validates syntax, and strips any "+tag" suffix
// from the local part (closes audit P0 login "+tag" rate-limit bypass).
func NormalizeEmail(raw string) (string, error) {
	s := strings.ToLower(strings.TrimSpace(raw))
	if s == "" || len(s) > 254 {
		return "", ErrInvalidEmail
	}
	at := strings.IndexByte(s, '@')
	if at <= 0 || at != strings.LastIndexByte(s, '@') || at == len(s)-1 {
		return "", ErrInvalidEmail
	}
	local := s[:at]
	domain := s[at+1:]
	if len(local) > 64 || len(domain) > 253 {
		return "", ErrInvalidEmail
	}
	for i := 0; i < len(local); i++ {
		if !isAllowedLocalByte(local[i]) {
			return "", ErrInvalidEmail
		}
	}
	if local[0] == '.' || local[len(local)-1] == '.' || strings.Contains(local, "..") {
		return "", ErrInvalidEmail
	}

	// Strip "+tag" from local part.
	if plus := strings.IndexByte(local, '+'); plus >= 0 {
		local = local[:plus]
	}
	if local == "" || local[len(local)-1] == '.' {
		return "", ErrInvalidEmail
	}

	if !isValidDomain(domain) {
		return "", ErrInvalidEmail
	}
	return local + "@" + domain, nil
}

func isAllowedLocalByte(b byte) bool {
	if (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') {
		return true
	}
	switch b {
	case '.', '_', '-', '+':
		return true
	default:
		return false
	}
}

func isValidDomain(domain string) bool {
	if !strings.Contains(domain, ".") || domain[0] == '.' || domain[len(domain)-1] == '.' {
		return false
	}
	labels := strings.Split(domain, ".")
	if len(labels) < 2 {
		return false
	}
	for _, lbl := range labels {
		if len(lbl) == 0 || len(lbl) > 63 || lbl[0] == '-' || lbl[len(lbl)-1] == '-' {
			return false
		}
		for i := 0; i < len(lbl); i++ {
			b := lbl[i]
			if !((b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == '-') {
				return false
			}
		}
	}
	// TLD must be at least 2 characters.
	return len(labels[len(labels)-1]) >= 2
}

// ServiceConfig configures auth.Service behavior.
type ServiceConfig struct {
	InviteRequired  bool
	AccessTokenTTL  time.Duration
	RefreshTokenTTL time.Duration
	Now             func() time.Time
}

// RegisterRequest captures user registration inputs.
type RegisterRequest struct {
	Email      string
	Password   string
	InviteCode string
	ClientIP   string
	UserAgent  string
}

// AuthResult contains the authenticated user and newly issued opaque token pair.
type AuthResult struct {
	User             pg.User
	AccessToken      string
	RefreshToken     string
	AccessExpiresAt  time.Time
	RefreshExpiresAt time.Time
}

// Service coordinates user registration, login, token rotation, logout, and bearer auth.
type Service struct {
	store  pg.Store
	hasher *PasswordHasher
	cfg    ServiceConfig
}

// NewService creates an auth.Service.
func NewService(store pg.Store, hasher *PasswordHasher, cfg ServiceConfig) *Service {
	if cfg.AccessTokenTTL <= 0 {
		cfg.AccessTokenTTL = time.Hour
	}
	if cfg.RefreshTokenTTL <= 0 {
		cfg.RefreshTokenTTL = 30 * 24 * time.Hour
	}
	if cfg.Now == nil {
		cfg.Now = func() time.Time { return time.Now().UTC() }
	}
	return &Service{
		store:  store,
		hasher: hasher,
		cfg:    cfg,
	}
}

func (s *Service) now() time.Time {
	return s.cfg.Now().UTC()
}

// Register creates a new user (requiring a valid invite code when InviteRequired is true)
// and issues an initial access + refresh token pair.
func (s *Service) Register(ctx context.Context, req RegisterRequest) (AuthResult, error) {
	normEmail, err := NormalizeEmail(req.Email)
	if err != nil {
		return AuthResult{}, err
	}
	if err := ValidatePassword(req.Password); err != nil {
		return AuthResult{}, err
	}

	inviteCode := strings.TrimSpace(req.InviteCode)
	if s.cfg.InviteRequired && inviteCode == "" {
		// Uniform error: never reveal whether invite is missing, nonexistent, expired, used, or revoked.
		return AuthResult{}, ErrInvalidInvite
	}

	pwHash, err := s.hasher.Hash(ctx, req.Password)
	if err != nil {
		return AuthResult{}, err
	}

	var user pg.User
	if s.cfg.InviteRequired {
		codeHash := HashToken(inviteCode)
		var ipHash, uaHash string
		if ip := strings.TrimSpace(req.ClientIP); ip != "" {
			ipHash = HashToken(ip)
		}
		if ua := strings.TrimSpace(req.UserAgent); ua != "" {
			uaHash = HashToken(ua)
		}
		user, err = s.store.CreateUserWithInvite(ctx, normEmail, pwHash, codeHash, ipHash, uaHash)
		if err != nil {
			switch {
			case errors.Is(err, pg.ErrInvalidInvite):
				return AuthResult{}, ErrInvalidInvite
			case errors.Is(err, pg.ErrConflict):
				return AuthResult{}, ErrEmailExists
			default:
				return AuthResult{}, err
			}
		}
	} else {
		user, err = s.store.CreateUser(ctx, normEmail, pwHash)
		if err != nil {
			if errors.Is(err, pg.ErrConflict) {
				return AuthResult{}, ErrEmailExists
			}
			return AuthResult{}, err
		}
	}

	return s.issueTokens(ctx, user)
}

// Login verifies email + password using timing-safe dummy verification on unknown emails.
func (s *Service) Login(ctx context.Context, email, password string) (AuthResult, error) {
	normEmail, err := NormalizeEmail(email)
	if err != nil || password == "" || len(password) > maxPasswordLen {
		_ = s.hasher.VerifyDummy(ctx, password)
		return AuthResult{}, ErrInvalidCredentials
	}

	user, err := s.store.GetUserByEmail(ctx, normEmail)
	if err != nil {
		if errors.Is(err, pg.ErrNotFound) {
			if dummyErr := s.hasher.VerifyDummy(ctx, password); dummyErr != nil {
				return AuthResult{}, dummyErr
			}
			return AuthResult{}, ErrInvalidCredentials
		}
		return AuthResult{}, err
	}

	if user.PasswordHash == "" {
		if dummyErr := s.hasher.VerifyDummy(ctx, password); dummyErr != nil {
			return AuthResult{}, dummyErr
		}
		return AuthResult{}, ErrInvalidCredentials
	}

	ok, err := s.hasher.Verify(ctx, password, user.PasswordHash)
	if err != nil {
		return AuthResult{}, err
	}
	if !ok {
		return AuthResult{}, ErrInvalidCredentials
	}
	if user.DisabledAt != nil {
		return AuthResult{}, ErrUserDisabled
	}

	return s.issueTokens(ctx, user)
}

// Refresh rotates a refresh token. Reusing a previously revoked refresh token triggers
// family-wide revocation of all user tokens and returns ErrTokenReused.
func (s *Service) Refresh(ctx context.Context, refreshToken string) (AuthResult, error) {
	raw := strings.TrimSpace(refreshToken)
	if raw == "" {
		return AuthResult{}, ErrUnauthorized
	}

	newAccess, newAccessHash, err := GenerateOpaqueToken()
	if err != nil {
		return AuthResult{}, err
	}
	newRefresh, newRefreshHash, err := GenerateOpaqueToken()
	if err != nil {
		return AuthResult{}, err
	}
	now := s.now()
	accessExp := now.Add(s.cfg.AccessTokenTTL)
	refreshExp := now.Add(s.cfg.RefreshTokenTTL)

	user, err := s.store.RotateRefreshToken(ctx, HashToken(raw), newAccessHash, accessExp, newRefreshHash, refreshExp)
	if err != nil {
		switch {
		case errors.Is(err, pg.ErrTokenReused):
			return AuthResult{}, ErrTokenReused
		case errors.Is(err, pg.ErrTokenExpired):
			return AuthResult{}, ErrTokenExpired
		case errors.Is(err, pg.ErrUserDisabled):
			return AuthResult{}, ErrUserDisabled
		case errors.Is(err, pg.ErrNotFound):
			return AuthResult{}, ErrUnauthorized
		default:
			return AuthResult{}, err
		}
	}

	return AuthResult{
		User:             user,
		AccessToken:      newAccess,
		RefreshToken:     newRefresh,
		AccessExpiresAt:  accessExp,
		RefreshExpiresAt: refreshExp,
	}, nil
}

// Logout revokes the supplied access token.
func (s *Service) Logout(ctx context.Context, bearerToken string) error {
	tok := stripBearerPrefix(bearerToken)
	if tok == "" {
		return ErrUnauthorized
	}
	return s.store.RevokeAccessToken(ctx, HashToken(tok))
}

// LogoutAll revokes all access and refresh tokens for userID.
func (s *Service) LogoutAll(ctx context.Context, userID string) error {
	return s.store.RevokeAllUserTokens(ctx, userID)
}

// Authenticate validates a bearer access token and returns the active session.
func (s *Service) Authenticate(ctx context.Context, bearerToken string) (pg.AccessSession, error) {
	tok := stripBearerPrefix(bearerToken)
	if tok == "" {
		return pg.AccessSession{}, ErrUnauthorized
	}
	sess, err := s.store.LookupAccessToken(ctx, HashToken(tok))
	if err != nil {
		switch {
		case errors.Is(err, pg.ErrTokenExpired):
			return pg.AccessSession{}, ErrTokenExpired
		case errors.Is(err, pg.ErrUserDisabled):
			return pg.AccessSession{}, ErrUserDisabled
		case errors.Is(err, pg.ErrNotFound):
			return pg.AccessSession{}, ErrUnauthorized
		default:
			return pg.AccessSession{}, err
		}
	}
	return sess, nil
}

func (s *Service) issueTokens(ctx context.Context, user pg.User) (AuthResult, error) {
	accessRaw, accessHash, err := GenerateOpaqueToken()
	if err != nil {
		return AuthResult{}, err
	}
	refreshRaw, refreshHash, err := GenerateOpaqueToken()
	if err != nil {
		return AuthResult{}, err
	}
	now := s.now()
	accessExp := now.Add(s.cfg.AccessTokenTTL)
	refreshExp := now.Add(s.cfg.RefreshTokenTTL)

	if err := s.store.CreateTokens(ctx, user.ID, accessHash, accessExp, refreshHash, refreshExp); err != nil {
		return AuthResult{}, err
	}
	return AuthResult{
		User:             user,
		AccessToken:      accessRaw,
		RefreshToken:     refreshRaw,
		AccessExpiresAt:  accessExp,
		RefreshExpiresAt: refreshExp,
	}, nil
}

func stripBearerPrefix(v string) string {
	trimmed := strings.TrimSpace(v)
	if len(trimmed) > 7 && strings.EqualFold(trimmed[:7], "Bearer ") {
		trimmed = strings.TrimSpace(trimmed[7:])
	}
	if strings.ContainsAny(trimmed, " \t\r\n") {
		return ""
	}
	return trimmed
}
