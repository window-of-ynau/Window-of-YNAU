package entitlement

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"strings"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/config"
	"github.com/window-of-ynau/yunong/server/internal/pg"
)

// Sentinel errors returned by entitlement.Service.
var (
	ErrEntitlementExpired = errors.New("entitlement: plan missing or expired")
	ErrModelNotAllowed    = errors.New("entitlement: model not allowed")
	ErrInvalidRedeemCode  = errors.New("entitlement: invalid redeem code")
)

// ServiceConfig configures entitlement checks and model allowlist matching.
type ServiceConfig struct {
	Required      bool
	AllowedModels []string
	AllowAnyModel bool
	Now           func() time.Time
}

// ServiceConfigFromApp builds a ServiceConfig from the top-level application config.
func ServiceConfigFromApp(cfg config.Config) ServiceConfig {
	allowed := make([]string, len(cfg.AllowedModels))
	copy(allowed, cfg.AllowedModels)
	return ServiceConfig{
		Required:      cfg.EntitlementRequired,
		AllowedModels: allowed,
		AllowAnyModel: cfg.AllowAnyModel,
	}
}

// Service enforces time-based plan entitlements, atomic redeem code consumption,
// and server-side model allowlists.
type Service struct {
	store pg.Store
	cfg   ServiceConfig
}

// NewService constructs an entitlement.Service.
func NewService(store pg.Store, cfg ServiceConfig) *Service {
	if cfg.Now == nil {
		cfg.Now = func() time.Time { return time.Now().UTC() }
	}
	allowedCopy := make([]string, len(cfg.AllowedModels))
	copy(allowedCopy, cfg.AllowedModels)
	cfg.AllowedModels = allowedCopy
	return &Service{
		store: store,
		cfg:   cfg,
	}
}

func (s *Service) now() time.Time {
	return s.cfg.Now().UTC()
}

// CheckActive verifies that userID holds an active entitlement at the current time.
// When ServiceConfig.Required is false, a missing entitlement returns (nil, nil).
func (s *Service) CheckActive(ctx context.Context, userID string) (*pg.Entitlement, error) {
	now := s.now()
	if strings.TrimSpace(userID) == "" {
		if !s.cfg.Required {
			return nil, nil
		}
		return nil, ErrEntitlementExpired
	}

	ent, err := s.store.GetActiveEntitlement(ctx, userID, now)
	if err != nil {
		if errors.Is(err, pg.ErrNotFound) {
			if !s.cfg.Required {
				return nil, nil
			}
			return nil, ErrEntitlementExpired
		}
		return nil, err
	}
	if ent == nil || !ent.ExpiresAt.After(now) {
		if !s.cfg.Required {
			return nil, nil
		}
		return nil, ErrEntitlementExpired
	}
	return ent, nil
}

// Redeem atomically redeems a plan code for userID, extending any existing active
// entitlement or starting a new period from now.
func (s *Service) Redeem(ctx context.Context, userID, rawCode string) (pg.Entitlement, error) {
	code := strings.TrimSpace(rawCode)
	if code == "" || strings.TrimSpace(userID) == "" {
		return pg.Entitlement{}, ErrInvalidRedeemCode
	}
	sum := sha256.Sum256([]byte(code))
	codeHash := hex.EncodeToString(sum[:])

	ent, err := s.store.RedeemPlanCode(ctx, userID, code, codeHash, s.now())
	if err != nil {
		if errors.Is(err, pg.ErrInvalidRedeemCode) {
			return pg.Entitlement{}, ErrInvalidRedeemCode
		}
		return pg.Entitlement{}, err
	}
	return ent, nil
}

// IsModelAllowed reports whether model matches the configured server allowlist.
func (s *Service) IsModelAllowed(model string) bool {
	return config.MatchAllowedModel(s.cfg.AllowedModels, s.cfg.AllowAnyModel, model)
}

// CheckModel returns nil if model is permitted, or ErrModelNotAllowed otherwise.
func (s *Service) CheckModel(model string) error {
	if !s.IsModelAllowed(model) {
		return ErrModelNotAllowed
	}
	return nil
}

// AllowedModels returns a defensive copy of the configured model allowlist.
func (s *Service) AllowedModels() []string {
	out := make([]string, len(s.cfg.AllowedModels))
	copy(out, s.cfg.AllowedModels)
	return out
}

// GrantAdmin grants or extends an entitlement via the admin channel.
func (s *Service) GrantAdmin(ctx context.Context, userID, planCode string, validDays int) (pg.Entitlement, error) {
	if strings.TrimSpace(userID) == "" || strings.TrimSpace(planCode) == "" || validDays <= 0 {
		return pg.Entitlement{}, errors.New("entitlement: invalid admin grant arguments")
	}
	return s.store.GrantEntitlement(ctx, userID, planCode, validDays, "admin")
}
