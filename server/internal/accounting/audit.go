package accounting

import (
	"context"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/limiter"
	"github.com/window-of-ynau/yunong/server/internal/pg"
)

const (
	defaultAuditQueueCap     = 1024
	defaultAuditWriteTimeout = 5 * time.Second
	defaultUnauthAuditRate   = 2.0 // events/sec per key
	defaultUnauthAuditBurst  = 5.0
)

// AuditWriterConfig configures AuditWriter bounds and unauthenticated audit rate limiting.
type AuditWriterConfig struct {
	QueueCapacity    int
	WriteTimeout     time.Duration
	UnauthRatePerSec float64
	UnauthBurst      float64
	UnauthMaxKeys    int
	UnauthTTL        time.Duration
	Now              func() time.Time
}

// AuditStats reports atomic counters for observability and testing.
type AuditStats struct {
	Written     int64
	Dropped     int64
	RateLimited int64
	Errors      int64
}

// AuditWriter asynchronously persists audit_logs through a bounded buffered channel
// with per-key rate limiting on unauthenticated auth failures to prevent DB write amplification.
type AuditWriter struct {
	store        pg.Store
	writeTimeout time.Duration
	unauthLim    *limiter.BucketLimiter

	mu     sync.RWMutex
	closed bool
	ch     chan pg.AuditEvent
	done   chan struct{}

	written     atomic.Int64
	dropped     atomic.Int64
	rateLimited atomic.Int64
	errCount    atomic.Int64
}

// NewAuditWriter starts a bounded background AuditWriter worker.
func NewAuditWriter(store pg.Store, cfg AuditWriterConfig) *AuditWriter {
	if cfg.QueueCapacity <= 0 {
		cfg.QueueCapacity = defaultAuditQueueCap
	}
	if cfg.WriteTimeout <= 0 {
		cfg.WriteTimeout = defaultAuditWriteTimeout
	}
	if cfg.UnauthRatePerSec <= 0 {
		cfg.UnauthRatePerSec = defaultUnauthAuditRate
	}
	if cfg.UnauthBurst < 1 {
		cfg.UnauthBurst = defaultUnauthAuditBurst
	}
	if cfg.UnauthMaxKeys <= 0 {
		cfg.UnauthMaxKeys = 4096
	}
	if cfg.UnauthTTL <= 0 {
		cfg.UnauthTTL = 10 * time.Minute
	}

	w := &AuditWriter{
		store:        store,
		writeTimeout: cfg.WriteTimeout,
		unauthLim: limiter.NewBucketLimiter(limiter.Config{
			Rate:    cfg.UnauthRatePerSec,
			Burst:   cfg.UnauthBurst,
			MaxKeys: cfg.UnauthMaxKeys,
			TTL:     cfg.UnauthTTL,
			Now:     cfg.Now,
		}),
		ch:   make(chan pg.AuditEvent, cfg.QueueCapacity),
		done: make(chan struct{}),
	}
	go w.worker()
	return w
}

func isUnauthenticatedAuthFailure(ev pg.AuditEvent) bool {
	return ev.UserID == "" && ev.Decision == "deny" && strings.HasPrefix(ev.Action, "auth.")
}

// Enqueue schedules ev for async persistence. Returns false if rate-limited, queue full, or closed.
// rateKey identifies the caller (e.g. client IP) for unauthenticated auth failure throttling.
func (w *AuditWriter) Enqueue(ev pg.AuditEvent, rateKey string) bool {
	if isUnauthenticatedAuthFailure(ev) {
		key := strings.TrimSpace(rateKey)
		if key == "" {
			key = ev.Target
		}
		if key == "" {
			key = "_anonymous"
		}
		if !w.unauthLim.Allow(key) {
			w.rateLimited.Add(1)
			return false
		}
	}

	w.mu.RLock()
	defer w.mu.RUnlock()
	if w.closed {
		w.dropped.Add(1)
		return false
	}
	select {
	case w.ch <- ev:
		return true
	default:
		w.dropped.Add(1)
		return false
	}
}

func (w *AuditWriter) worker() {
	defer close(w.done)
	for ev := range w.ch {
		if w.store == nil {
			continue
		}
		ctx, cancel := context.WithTimeout(context.Background(), w.writeTimeout)
		err := w.store.InsertAuditLog(ctx, ev)
		cancel()
		if err != nil {
			w.errCount.Add(1)
		} else {
			w.written.Add(1)
		}
	}
}

// Close stops accepting new events and waits for queued events to drain or ctx to expire.
func (w *AuditWriter) Close(ctx context.Context) error {
	w.mu.Lock()
	if !w.closed {
		w.closed = true
		close(w.ch)
	}
	w.mu.Unlock()

	if ctx == nil {
		ctx = context.Background()
	}
	select {
	case <-w.done:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// Stats returns a snapshot of AuditWriter counters.
func (w *AuditWriter) Stats() AuditStats {
	return AuditStats{
		Written:     w.written.Load(),
		Dropped:     w.dropped.Load(),
		RateLimited: w.rateLimited.Load(),
		Errors:      w.errCount.Load(),
	}
}
