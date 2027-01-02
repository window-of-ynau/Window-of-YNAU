package httpapi

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/config"
	"github.com/window-of-ynau/yunong/server/internal/entitlement"
	"github.com/window-of-ynau/yunong/server/internal/kb"
	"github.com/window-of-ynau/yunong/server/internal/pg"
	"github.com/window-of-ynau/yunong/server/internal/proxy"
)

var (
	_ kb.Repository          = (*PGKBRepository)(nil)
	_ kb.EntitlementChecker  = (*EntitlementKBChecker)(nil)
	_ proxy.UpstreamResolver = (*ConfigUpstreamResolver)(nil)
	_ proxy.UpstreamPool     = (*ConfigUpstreamPool)(nil)
)

// PGKBRepository adapts pg.Store to kb.Repository.
type PGKBRepository struct {
	Store pg.Store
}

func (r *PGKBRepository) ListActivePacks(ctx context.Context) ([]kb.PackRecord, error) {
	packs, err := r.Store.ListActiveKBPacks(ctx)
	if err != nil {
		return nil, err
	}
	out := make([]kb.PackRecord, 0, len(packs))
	for _, p := range packs {
		out = append(out, pgPackToKB(p))
	}
	return out, nil
}

func (r *PGKBRepository) GetPack(ctx context.Context, packID string) (*kb.PackRecord, error) {
	p, err := r.Store.GetKBPack(ctx, packID)
	if err != nil {
		if errors.Is(err, pg.ErrNotFound) {
			return nil, kb.ErrPackNotFound
		}
		return nil, err
	}
	rec := pgPackToKB(p)
	return &rec, nil
}

func (r *PGKBRepository) UpsertPack(ctx context.Context, pack kb.PackRecord) error {
	_, err := r.Store.UpsertKBPack(ctx, pg.KBPack{
		PackID:         pack.PackID,
		Name:           pack.Name,
		Description:    pack.Description,
		SchoolScope:    pack.SchoolScope,
		CurrentVersion: pack.CurrentVersion,
		KeyVersion:     pack.KeyVersion,
		DEKWrapped:     pack.DEKWrapped,
		SigningPubKey:  pack.SigningPubKey,
		Active:         pack.Active,
		CreatedAt:      pack.CreatedAt,
		UpdatedAt:      pack.UpdatedAt,
	})
	return err
}

func (r *PGKBRepository) UpsertEntries(ctx context.Context, packID string, entries []kb.Entry) error {
	var maxVer int64 = 1
	pgEntries := make([]pg.KBEntry, 0, len(entries))
	for _, e := range entries {
		if e.Version > maxVer {
			maxVer = e.Version
		}
		pgEntries = append(pgEntries, pg.KBEntry{
			PackID:    packID,
			EntryID:   e.EntryID,
			Version:   e.Version,
			Category:  e.Category,
			Title:     e.Title,
			Content:   e.Content,
			SourceRef: e.SourceRef,
			Tags:      e.Tags,
			Deleted:   e.Deleted,
			UpdatedAt: e.UpdatedAt,
		})
	}
	return r.Store.UpsertKBEntries(ctx, packID, pgEntries, maxVer)
}

func (r *PGKBRepository) GetDiffEntries(ctx context.Context, packID string, sinceVersion int64) ([]kb.Entry, error) {
	entries, err := r.Store.GetKBDiffEntries(ctx, packID, sinceVersion)
	if err != nil {
		return nil, err
	}
	out := make([]kb.Entry, 0, len(entries))
	for _, e := range entries {
		out = append(out, kb.Entry{
			EntryID:   e.EntryID,
			Version:   e.Version,
			Category:  e.Category,
			Title:     e.Title,
			Content:   e.Content,
			SourceRef: e.SourceRef,
			Tags:      e.Tags,
			Deleted:   e.Deleted,
			UpdatedAt: e.UpdatedAt,
		})
	}
	return out, nil
}

func (r *PGKBRepository) RecordLease(ctx context.Context, userID, packID string, keyVersion int, expiresAt time.Time) error {
	_, err := r.Store.RecordKBLease(ctx, pg.KBLeaseRecord{
		UserID:     userID,
		PackID:     packID,
		KeyVersion: keyVersion,
		ExpiresAt:  expiresAt,
	})
	return err
}

func pgPackToKB(p pg.KBPack) kb.PackRecord {
	return kb.PackRecord{
		PackID:         p.PackID,
		Name:           p.Name,
		Description:    p.Description,
		SchoolScope:    p.SchoolScope,
		CurrentVersion: p.CurrentVersion,
		KeyVersion:     p.KeyVersion,
		DEKWrapped:     p.DEKWrapped,
		SigningPubKey:  p.SigningPubKey,
		Active:         p.Active,
		CreatedAt:      p.CreatedAt,
		UpdatedAt:      p.UpdatedAt,
	}
}

// EntitlementKBChecker adapts entitlement.Service to kb.EntitlementChecker.
type EntitlementKBChecker struct {
	Entitlement *entitlement.Service
}

func (c *EntitlementKBChecker) HasActiveEntitlement(ctx context.Context, userID string) (bool, error) {
	if c.Entitlement == nil {
		return false, nil
	}
	_, err := c.Entitlement.CheckActive(ctx, userID)
	if err != nil {
		if errors.Is(err, entitlement.ErrEntitlementExpired) {
			return false, nil
		}
		return false, err
	}
	return true, nil
}

// ConfigUpstreamResolver adapts config.Config to proxy.UpstreamResolver.
type ConfigUpstreamResolver struct {
	Config config.Config
}

func (r *ConfigUpstreamResolver) ResolveChat(_ context.Context, protocol, _ string) (proxy.UpstreamTarget, error) {
	baseURL, apiKey := r.Config.ResolveUpstream(protocol)
	if strings.TrimSpace(baseURL) == "" {
		return proxy.UpstreamTarget{}, fmt.Errorf("upstream not configured for protocol %q", protocol)
	}
	return proxy.UpstreamTarget{
		URL:    baseURL,
		APIKey: apiKey,
	}, nil
}

// ConfigUpstreamPool adapts config.Config to proxy.UpstreamPool across all
// 7 server-managed upstream capability families, using proxy.MultiTargetPool
// for multi-gateway failover and session affinity.
type ConfigUpstreamPool struct {
	Config config.Config

	once sync.Once
	pool *proxy.MultiTargetPool
}

// NewConfigUpstreamPool constructs a ConfigUpstreamPool eagerly initialized from cfg.
func NewConfigUpstreamPool(cfg config.Config) *ConfigUpstreamPool {
	p := &ConfigUpstreamPool{Config: cfg}
	p.init()
	return p
}

func (p *ConfigUpstreamPool) init() {
	p.once.Do(func() {
		p.pool = &proxy.MultiTargetPool{
			Targets: buildConfigPoolTargets(p.Config),
		}
	})
}

func (p *ConfigUpstreamPool) Acquire(ctx context.Context, req proxy.UpstreamRequest) (proxy.UpstreamLease, error) {
	if p == nil {
		return proxy.UpstreamLease{}, errors.New("config upstream pool is nil")
	}
	p.init()
	if req.Kind == proxy.UpstreamSearch &&
		strings.TrimSpace(p.Config.SearchProvider) == "" &&
		strings.TrimSpace(p.Config.SearchUpstreamURL) == "" &&
		strings.TrimSpace(req.Protocol) == "" {
		return proxy.UpstreamLease{}, errors.New("search upstream not configured")
	}
	lease, err := p.pool.Acquire(ctx, req)
	if err != nil {
		return proxy.UpstreamLease{}, err
	}
	if req.Kind == proxy.UpstreamSearch && strings.TrimSpace(lease.Target.Provider) == "" {
		lease.Target.Provider = strings.ToLower(strings.TrimSpace(req.Protocol))
	}
	return lease, nil
}

func buildConfigPoolTargets(cfg config.Config) map[proxy.UpstreamKind][]proxy.UpstreamTarget {
	targets := make(map[proxy.UpstreamKind][]proxy.UpstreamTarget, 7)

	gatewayTargets := func(apiKey, provider, model string) []proxy.UpstreamTarget {
		out := make([]proxy.UpstreamTarget, 0, len(cfg.UpstreamGatewayURLs))
		for _, raw := range cfg.UpstreamGatewayURLs {
			u := strings.TrimSpace(raw)
			if u == "" {
				continue
			}
			out = append(out, proxy.UpstreamTarget{
				URL:           u,
				APIKey:        apiKey,
				Provider:      provider,
				UpstreamModel: model,
				ChannelID:     fmt.Sprintf("gateway-%d", len(out)),
			})
		}
		return out
	}

	addChatTargets := func(kind proxy.UpstreamKind, specificURL, specificKey string) {
		if strings.TrimSpace(specificURL) != "" || strings.TrimSpace(cfg.UpstreamBaseURL) != "" {
			baseURL, apiKey := cfg.ResolveUpstream(string(kind))
			if strings.TrimSpace(baseURL) != "" {
				targets[kind] = []proxy.UpstreamTarget{{
					URL:       baseURL,
					APIKey:    apiKey,
					ChannelID: "config:" + string(kind),
				}}
			}
			return
		}
		if len(cfg.UpstreamGatewayURLs) > 0 {
			apiKey := firstNonEmptyString(strings.TrimSpace(specificKey), strings.TrimSpace(cfg.UpstreamAPIKey), cfg.UpstreamGatewayKey)
			if gw := gatewayTargets(apiKey, "", ""); len(gw) > 0 {
				targets[kind] = gw
			}
		}
	}

	addChatTargets(proxy.UpstreamChatCompletions, cfg.UpstreamCompletionsURL, cfg.UpstreamCompletionsKey)
	addChatTargets(proxy.UpstreamChatResponses, cfg.UpstreamResponsesURL, cfg.UpstreamResponsesKey)
	addChatTargets(proxy.UpstreamAnthropicMessages, cfg.UpstreamMessagesURL, cfg.UpstreamMessagesKey)
	addChatTargets(proxy.UpstreamGeminiGenerate, cfg.UpstreamGeminiURL, cfg.UpstreamGeminiKey)

	searchProvider := strings.ToLower(strings.TrimSpace(cfg.SearchProvider))
	if strings.TrimSpace(cfg.SearchUpstreamURL) != "" || strings.TrimSpace(cfg.SearchUpstreamKey) != "" {
		targets[proxy.UpstreamSearch] = []proxy.UpstreamTarget{{
			URL:       cfg.SearchUpstreamURL,
			APIKey:    cfg.SearchUpstreamKey,
			Provider:  searchProvider,
			ChannelID: "config:search",
		}}
	} else if searchProvider != "" && len(cfg.UpstreamGatewayURLs) > 0 {
		if gw := gatewayTargets(cfg.UpstreamGatewayKey, searchProvider, ""); len(gw) > 0 {
			targets[proxy.UpstreamSearch] = gw
		}
	} else if searchProvider != "" {
		targets[proxy.UpstreamSearch] = []proxy.UpstreamTarget{{
			URL:       cfg.SearchUpstreamURL,
			APIKey:    cfg.SearchUpstreamKey,
			Provider:  searchProvider,
			ChannelID: "config:search",
		}}
	}

	if strings.TrimSpace(cfg.UpstreamEmbeddingURL) != "" {
		targets[proxy.UpstreamEmbedding] = []proxy.UpstreamTarget{{
			URL:           strings.TrimSpace(cfg.UpstreamEmbeddingURL),
			APIKey:        cfg.UpstreamEmbeddingKey,
			UpstreamModel: cfg.UpstreamEmbeddingModel,
			ChannelID:     "config:embedding",
		}}
	} else if len(cfg.UpstreamGatewayURLs) > 0 {
		apiKey := firstNonEmptyString(strings.TrimSpace(cfg.UpstreamEmbeddingKey), cfg.UpstreamGatewayKey)
		if gw := gatewayTargets(apiKey, "", cfg.UpstreamEmbeddingModel); len(gw) > 0 {
			targets[proxy.UpstreamEmbedding] = gw
		}
	}

	if strings.TrimSpace(cfg.UpstreamRerankURL) != "" {
		targets[proxy.UpstreamRerank] = []proxy.UpstreamTarget{{
			URL:           strings.TrimSpace(cfg.UpstreamRerankURL),
			APIKey:        cfg.UpstreamRerankKey,
			UpstreamModel: cfg.UpstreamRerankModel,
			ChannelID:     "config:rerank",
		}}
	} else if len(cfg.UpstreamGatewayURLs) > 0 {
		apiKey := firstNonEmptyString(strings.TrimSpace(cfg.UpstreamRerankKey), cfg.UpstreamGatewayKey)
		if gw := gatewayTargets(apiKey, "", cfg.UpstreamRerankModel); len(gw) > 0 {
			targets[proxy.UpstreamRerank] = gw
		}
	}

	return targets
}

func firstNonEmptyString(values ...string) string {
	for _, v := range values {
		if v != "" {
			return v
		}
	}
	return ""
}
