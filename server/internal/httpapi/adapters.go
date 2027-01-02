package httpapi

import (
	"context"
	"errors"
	"fmt"
	"strings"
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
// 7 server-managed upstream capability families.
type ConfigUpstreamPool struct {
	Config config.Config
}

func (p *ConfigUpstreamPool) Acquire(_ context.Context, req proxy.UpstreamRequest) (proxy.UpstreamLease, error) {
	switch req.Kind {
	case proxy.UpstreamChatCompletions,
		proxy.UpstreamChatResponses,
		proxy.UpstreamAnthropicMessages,
		proxy.UpstreamGeminiGenerate:
		protocol := strings.TrimSpace(req.Protocol)
		if protocol == "" {
			protocol = string(req.Kind)
		}
		baseURL, apiKey := p.Config.ResolveUpstream(protocol)
		if strings.TrimSpace(baseURL) == "" {
			return proxy.UpstreamLease{}, fmt.Errorf("upstream not configured for kind %q", req.Kind)
		}
		return proxy.NewUpstreamLease(proxy.UpstreamTarget{
			URL:       baseURL,
			APIKey:    apiKey,
			ChannelID: "config:" + string(req.Kind),
		}, nil), nil

	case proxy.UpstreamSearch:
		provider := strings.ToLower(strings.TrimSpace(p.Config.SearchProvider))
		if provider == "" {
			provider = strings.ToLower(strings.TrimSpace(req.Protocol))
		}
		if provider == "" && strings.TrimSpace(p.Config.SearchUpstreamURL) == "" {
			return proxy.UpstreamLease{}, errors.New("search upstream not configured")
		}
		return proxy.NewUpstreamLease(proxy.UpstreamTarget{
			URL:       p.Config.SearchUpstreamURL,
			APIKey:    p.Config.SearchUpstreamKey,
			Provider:  provider,
			ChannelID: "config:search",
		}, nil), nil

	case proxy.UpstreamEmbedding:
		baseURL := strings.TrimSpace(p.Config.UpstreamEmbeddingURL)
		if baseURL == "" {
			return proxy.UpstreamLease{}, errors.New("embedding upstream not configured")
		}
		return proxy.NewUpstreamLease(proxy.UpstreamTarget{
			URL:           baseURL,
			APIKey:        p.Config.UpstreamEmbeddingKey,
			UpstreamModel: p.Config.UpstreamEmbeddingModel,
			ChannelID:     "config:embedding",
		}, nil), nil

	case proxy.UpstreamRerank:
		baseURL := strings.TrimSpace(p.Config.UpstreamRerankURL)
		if baseURL == "" {
			return proxy.UpstreamLease{}, errors.New("rerank upstream not configured")
		}
		return proxy.NewUpstreamLease(proxy.UpstreamTarget{
			URL:           baseURL,
			APIKey:        p.Config.UpstreamRerankKey,
			UpstreamModel: p.Config.UpstreamRerankModel,
			ChannelID:     "config:rerank",
		}, nil), nil

	default:
		return proxy.UpstreamLease{}, fmt.Errorf("unsupported upstream kind %q", req.Kind)
	}
}
