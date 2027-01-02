package proxy

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"time"
)

// UpstreamKind identifies a server-managed upstream capability family.
type UpstreamKind string

const (
	UpstreamChatCompletions   UpstreamKind = "openai_completions"
	UpstreamChatResponses     UpstreamKind = "openai_responses"
	UpstreamAnthropicMessages UpstreamKind = "anthropic_messages"
	UpstreamGeminiGenerate    UpstreamKind = "gemini_generate"
	UpstreamSearch            UpstreamKind = "search"
	UpstreamEmbedding         UpstreamKind = "embedding"
	UpstreamRerank            UpstreamKind = "rerank"
)

// UpstreamTarget holds the resolved upstream endpoint and server-side credential.
type UpstreamTarget struct {
	URL           string
	APIKey        string
	AuthHeader    string
	ExtraHeaders  map[string]string
	UpstreamModel string
	Provider      string
	ChannelID     string
}

// UpstreamRequest describes a single upstream acquisition request.
type UpstreamRequest struct {
	Kind      UpstreamKind
	Protocol  string
	Model     string
	Attempt   int
	SessionID string
	RequestID string
}

// UpstreamOutcome reports the result of an upstream call back to the pool
// for health scoring, circuit breaking, or channel failover.
type UpstreamOutcome struct {
	Success        bool
	StatusCode     int
	Retryable      bool
	Latency        time.Duration
	ErrReason      string
	ServedProvider string
	ServedModel    string
}

// UpstreamLease binds a selected UpstreamTarget with an optional outcome reporter.
type UpstreamLease struct {
	Target UpstreamTarget
	Report func(UpstreamOutcome)
}

// NewUpstreamLease constructs an UpstreamLease whose Report callback is invoked at most once.
func NewUpstreamLease(target UpstreamTarget, report func(UpstreamOutcome)) UpstreamLease {
	if report == nil {
		return UpstreamLease{Target: target}
	}
	var once sync.Once
	return UpstreamLease{
		Target: target,
		Report: func(outcome UpstreamOutcome) {
			once.Do(func() {
				report(outcome)
			})
		},
	}
}

// ReportOutcome safely invokes l.Report if non-nil.
func (l UpstreamLease) ReportOutcome(outcome UpstreamOutcome) {
	if l.Report != nil {
		l.Report(outcome)
	}
}

// UpstreamPool acquires an upstream target lease for any server-side capability family.
type UpstreamPool interface {
	Acquire(ctx context.Context, req UpstreamRequest) (UpstreamLease, error)
}

// UpstreamResolver resolves the upstream target for a given chat protocol and model.
// Kept for backwards compatibility with callers that only configure chat resolution.
type UpstreamResolver interface {
	ResolveChat(ctx context.Context, protocol, model string) (UpstreamTarget, error)
}

// StaticUpstreamResolver is a simple map-based UpstreamResolver keyed by protocol.
type StaticUpstreamResolver struct {
	Targets map[string]UpstreamTarget
}

// ResolveChat looks up the upstream target by protocol.
func (s StaticUpstreamResolver) ResolveChat(_ context.Context, protocol, _ string) (UpstreamTarget, error) {
	t, ok := s.Targets[protocol]
	if !ok || strings.TrimSpace(t.URL) == "" {
		return UpstreamTarget{}, fmt.Errorf("upstream target not configured for protocol %q", protocol)
	}
	return t, nil
}

type resolverPoolAdapter struct {
	resolver UpstreamResolver
}

// ResolverAsPool adapts a legacy UpstreamResolver into an UpstreamPool.
func ResolverAsPool(r UpstreamResolver) UpstreamPool {
	return resolverPoolAdapter{resolver: r}
}

func (a resolverPoolAdapter) Acquire(ctx context.Context, req UpstreamRequest) (UpstreamLease, error) {
	if a.resolver == nil {
		return UpstreamLease{}, errors.New("upstream resolver is nil")
	}
	protocol := strings.TrimSpace(req.Protocol)
	if protocol == "" {
		protocol = string(req.Kind)
	}
	target, err := a.resolver.ResolveChat(ctx, protocol, req.Model)
	if err != nil {
		return UpstreamLease{}, err
	}
	return NewUpstreamLease(target, nil), nil
}

// StaticUpstreamPool is a map-based UpstreamPool keyed by UpstreamKind,
// with an optional OnReport hook useful for testing and observability.
type StaticUpstreamPool struct {
	Targets  map[UpstreamKind]UpstreamTarget
	OnReport func(UpstreamKind, UpstreamOutcome)
}

// Acquire returns a lease for req.Kind from s.Targets.
func (s StaticUpstreamPool) Acquire(_ context.Context, req UpstreamRequest) (UpstreamLease, error) {
	t, ok := s.Targets[req.Kind]
	if !ok {
		return UpstreamLease{}, fmt.Errorf("upstream target not configured for kind %q", req.Kind)
	}
	if req.Kind == UpstreamSearch {
		if strings.TrimSpace(t.URL) == "" && strings.TrimSpace(t.Provider) == "" {
			return UpstreamLease{}, fmt.Errorf("upstream search target not configured")
		}
	} else if strings.TrimSpace(t.URL) == "" {
		return UpstreamLease{}, fmt.Errorf("upstream target URL empty for kind %q", req.Kind)
	}
	var report func(UpstreamOutcome)
	if s.OnReport != nil {
		kind := req.Kind
		onReport := s.OnReport
		report = func(outcome UpstreamOutcome) {
			onReport(kind, outcome)
		}
	}
	return NewUpstreamLease(t, report), nil
}

func isRetryableStatus(statusCode int) bool {
	return statusCode == http.StatusTooManyRequests ||
		statusCode == http.StatusRequestTimeout ||
		statusCode >= http.StatusInternalServerError
}

func sanitizeHeaderValue(v string) string {
	v = strings.ReplaceAll(v, "\r", "")
	v = strings.ReplaceAll(v, "\n", "")
	return strings.TrimSpace(v)
}

func applyUserAgentHeader(req *http.Request, userAgent string) {
	if req == nil {
		return
	}
	if ua := sanitizeHeaderValue(userAgent); ua != "" && req.Header.Get("User-Agent") == "" {
		req.Header.Set("User-Agent", ua)
	}
}

func extractMagpieAttribution(resp *http.Response) (provider, model string) {
	if resp == nil {
		return "", ""
	}
	return sanitizeHeaderValue(resp.Header.Get("X-Magpie-Provider")),
		sanitizeHeaderValue(resp.Header.Get("X-Magpie-Model"))
}

func clampMaxAttempts(n int) int {
	if n <= 1 {
		return 1
	}
	if n > 4 {
		return 4
	}
	return n
}

const (
	defaultPoolCooldown429        = 30 * time.Second
	defaultPoolCooldownErr        = 10 * time.Second
	defaultPoolAffinityTTL        = 10 * time.Minute
	defaultPoolMaxAffinityEntries = 4096
)

type poolTargetKey struct {
	kind UpstreamKind
	idx  int
}

type poolAffinityKey struct {
	kind      UpstreamKind
	sessionID string
	model     string
}

type poolAffinityEntry struct {
	targetIdx int
	expiresAt time.Time
}

// MultiTargetPool is a lightweight, thread-safe UpstreamPool supporting
// round-robin selection, per-target cooldowns on retryable failures, and
// bounded session affinity for sticky routing.
type MultiTargetPool struct {
	Targets            map[UpstreamKind][]UpstreamTarget
	Now                func() time.Time
	Cooldown429        time.Duration
	CooldownErr        time.Duration
	AffinityTTL        time.Duration
	MaxAffinityEntries int
	OnReport           func(UpstreamKind, UpstreamTarget, UpstreamOutcome)

	mu        sync.Mutex
	rr        map[UpstreamKind]int
	cooldowns map[poolTargetKey]time.Time
	affinity  map[poolAffinityKey]poolAffinityEntry
}

func (p *MultiTargetPool) now() time.Time {
	if p.Now != nil {
		return p.Now()
	}
	return time.Now()
}

func (p *MultiTargetPool) cooldown429() time.Duration {
	if p.Cooldown429 > 0 {
		return p.Cooldown429
	}
	return defaultPoolCooldown429
}

func (p *MultiTargetPool) cooldownErr() time.Duration {
	if p.CooldownErr > 0 {
		return p.CooldownErr
	}
	return defaultPoolCooldownErr
}

func (p *MultiTargetPool) affinityTTL() time.Duration {
	if p.AffinityTTL > 0 {
		return p.AffinityTTL
	}
	return defaultPoolAffinityTTL
}

func (p *MultiTargetPool) maxAffinityEntries() int {
	if p.MaxAffinityEntries > 0 {
		return p.MaxAffinityEntries
	}
	return defaultPoolMaxAffinityEntries
}

func (p *MultiTargetPool) ensureMapsLocked() {
	if p.rr == nil {
		p.rr = make(map[UpstreamKind]int)
	}
	if p.cooldowns == nil {
		p.cooldowns = make(map[poolTargetKey]time.Time)
	}
	if p.affinity == nil {
		p.affinity = make(map[poolAffinityKey]poolAffinityEntry)
	}
}

func isValidTargetForKind(kind UpstreamKind, t UpstreamTarget) bool {
	if kind == UpstreamSearch {
		return strings.TrimSpace(t.URL) != "" || strings.TrimSpace(t.Provider) != ""
	}
	return strings.TrimSpace(t.URL) != ""
}

func (p *MultiTargetPool) isCoolingLocked(kind UpstreamKind, idx int, now time.Time) (bool, time.Time) {
	until, ok := p.cooldowns[poolTargetKey{kind: kind, idx: idx}]
	if !ok {
		return false, time.Time{}
	}
	if !now.Before(until) {
		delete(p.cooldowns, poolTargetKey{kind: kind, idx: idx})
		return false, time.Time{}
	}
	return true, until
}

// Acquire selects an upstream target for req, preferring healthy session-affine
// targets on attempt 1 and falling back to round-robin or earliest-expiring cooldown.
func (p *MultiTargetPool) Acquire(_ context.Context, req UpstreamRequest) (UpstreamLease, error) {
	if p == nil {
		return UpstreamLease{}, errors.New("multi-target pool is nil")
	}
	targets := p.Targets[req.Kind]
	if len(targets) == 0 {
		return UpstreamLease{}, fmt.Errorf("upstream target not configured for kind %q", req.Kind)
	}

	p.mu.Lock()
	p.ensureMapsLocked()
	now := p.now()

	chosenIdx := -1
	if req.Attempt <= 1 && req.SessionID != "" {
		ak := poolAffinityKey{kind: req.Kind, sessionID: req.SessionID, model: req.Model}
		if entry, ok := p.affinity[ak]; ok {
			if now.Before(entry.expiresAt) &&
				entry.targetIdx >= 0 && entry.targetIdx < len(targets) &&
				isValidTargetForKind(req.Kind, targets[entry.targetIdx]) {
				if cooling, _ := p.isCoolingLocked(req.Kind, entry.targetIdx, now); !cooling {
					chosenIdx = entry.targetIdx
				}
			} else if !now.Before(entry.expiresAt) {
				delete(p.affinity, ak)
			}
		}
	}

	if chosenIdx == -1 {
		n := len(targets)
		start := p.rr[req.Kind] % n
		earliestIdx := -1
		var earliestUntil time.Time

		for offset := 0; offset < n; offset++ {
			idx := (start + offset) % n
			if !isValidTargetForKind(req.Kind, targets[idx]) {
				continue
			}
			cooling, until := p.isCoolingLocked(req.Kind, idx, now)
			if !cooling {
				chosenIdx = idx
				break
			}
			if earliestIdx == -1 || until.Before(earliestUntil) {
				earliestIdx = idx
				earliestUntil = until
			}
		}
		if chosenIdx == -1 {
			chosenIdx = earliestIdx
		}
		if chosenIdx != -1 {
			p.rr[req.Kind] = (chosenIdx + 1) % n
		}
	}

	if chosenIdx == -1 {
		p.mu.Unlock()
		return UpstreamLease{}, fmt.Errorf("upstream target not configured for kind %q", req.Kind)
	}

	chosenTarget := targets[chosenIdx]
	p.mu.Unlock()

	kind := req.Kind
	sessionID := req.SessionID
	model := req.Model
	report := func(outcome UpstreamOutcome) {
		p.reportOutcome(kind, chosenIdx, chosenTarget, sessionID, model, outcome)
	}
	return NewUpstreamLease(chosenTarget, report), nil
}

func (p *MultiTargetPool) reportOutcome(
	kind UpstreamKind,
	targetIdx int,
	target UpstreamTarget,
	sessionID string,
	model string,
	outcome UpstreamOutcome,
) {
	p.mu.Lock()
	p.ensureMapsLocked()
	now := p.now()
	tk := poolTargetKey{kind: kind, idx: targetIdx}

	if outcome.Success {
		delete(p.cooldowns, tk)
		if sessionID != "" {
			ak := poolAffinityKey{kind: kind, sessionID: sessionID, model: model}
			if _, exists := p.affinity[ak]; !exists {
				maxEntries := p.maxAffinityEntries()
				if len(p.affinity) >= maxEntries {
					for k, v := range p.affinity {
						if !now.Before(v.expiresAt) {
							delete(p.affinity, k)
						}
					}
				}
				for len(p.affinity) >= maxEntries {
					var (
						evictKey poolAffinityKey
						minExp   time.Time
						first    = true
					)
					for k, v := range p.affinity {
						if first || v.expiresAt.Before(minExp) {
							evictKey = k
							minExp = v.expiresAt
							first = false
						}
					}
					if first {
						break
					}
					delete(p.affinity, evictKey)
				}
			}
			p.affinity[ak] = poolAffinityEntry{
				targetIdx: targetIdx,
				expiresAt: now.Add(p.affinityTTL()),
			}
		}
	} else if outcome.Retryable {
		d := p.cooldownErr()
		if outcome.StatusCode == http.StatusTooManyRequests {
			d = p.cooldown429()
		}
		p.cooldowns[tk] = now.Add(d)
	}
	onReport := p.OnReport
	p.mu.Unlock()

	if onReport != nil {
		onReport(kind, target, outcome)
	}
}
