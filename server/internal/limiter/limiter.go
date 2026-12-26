package limiter

import (
	"container/list"
	"context"
	"math"
	"sync"
	"time"
)

const (
	defaultTTL     = 15 * time.Minute
	defaultMaxKeys = 10000
)

// Config configures a keyed token-bucket BucketLimiter.
type Config struct {
	Rate    float64       // tokens added per second
	Burst   float64       // maximum bucket capacity
	TTL     time.Duration // idle entry expiry duration
	MaxKeys int           // hard upper bound on tracked keys (LRU evicted when full)
	Now     func() time.Time
}

type bucketEntry struct {
	key        string
	tokens     float64
	lastRefill time.Time
	lastSeen   time.Time
}

// BucketLimiter is a concurrency-safe, bounded-memory keyed token-bucket rate limiter
// with O(1) LRU eviction and TTL expiry sweep.
type BucketLimiter struct {
	mu      sync.Mutex
	rate    float64
	burst   float64
	ttl     time.Duration
	maxKeys int
	nowFn   func() time.Time
	items   map[string]*list.Element
	lru     *list.List // front = most recently seen, back = least recently seen
}

// NewBucketLimiter creates a BucketLimiter with sensible safe defaults.
func NewBucketLimiter(cfg Config) *BucketLimiter {
	if cfg.Rate <= 0 {
		cfg.Rate = 1
	}
	if cfg.Burst < 1 {
		cfg.Burst = 1
	}
	if cfg.TTL <= 0 {
		cfg.TTL = defaultTTL
	}
	if cfg.MaxKeys <= 0 {
		cfg.MaxKeys = defaultMaxKeys
	}
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	return &BucketLimiter{
		rate:    cfg.Rate,
		burst:   cfg.Burst,
		ttl:     cfg.TTL,
		maxKeys: cfg.MaxKeys,
		nowFn:   cfg.Now,
		items:   make(map[string]*list.Element),
		lru:     list.New(),
	}
}

// Allow reports whether 1 token is available for key.
func (l *BucketLimiter) Allow(key string) bool {
	return l.AllowN(key, 1)
}

// AllowN reports whether n tokens are available for key.
func (l *BucketLimiter) AllowN(key string, n float64) bool {
	allowed, _ := l.allowN(key, n)
	return allowed
}

// AllowWithRetry checks 1 token and returns how long the caller should wait when denied.
func (l *BucketLimiter) AllowWithRetry(key string) (allowed bool, retryAfter time.Duration) {
	return l.allowN(key, 1)
}

func (l *BucketLimiter) allowN(key string, n float64) (bool, time.Duration) {
	if n <= 0 {
		return true, 0
	}
	l.mu.Lock()
	defer l.mu.Unlock()

	now := l.nowFn()
	if elem, ok := l.items[key]; ok {
		ent := elem.Value.(*bucketEntry)
		if now.Sub(ent.lastSeen) >= l.ttl {
			// Expired while sitting in map: reset to full burst.
			ent.tokens = l.burst
			ent.lastRefill = now
		} else if elapsed := now.Sub(ent.lastRefill).Seconds(); elapsed > 0 {
			ent.tokens = math.Min(l.burst, ent.tokens+elapsed*l.rate)
			ent.lastRefill = now
		}
		ent.lastSeen = now
		l.lru.MoveToFront(elem)
		return l.consumeLocked(ent, n)
	}

	// Enforce hard memory cap before inserting a new key.
	if len(l.items) >= l.maxKeys {
		l.sweepLocked(now)
	}
	for len(l.items) >= l.maxKeys {
		back := l.lru.Back()
		if back == nil {
			break
		}
		evicted := back.Value.(*bucketEntry)
		delete(l.items, evicted.key)
		l.lru.Remove(back)
	}

	ent := &bucketEntry{
		key:        key,
		tokens:     l.burst,
		lastRefill: now,
		lastSeen:   now,
	}
	elem := l.lru.PushFront(ent)
	l.items[key] = elem
	return l.consumeLocked(ent, n)
}

func (l *BucketLimiter) consumeLocked(ent *bucketEntry, n float64) (bool, time.Duration) {
	if ent.tokens >= n {
		ent.tokens -= n
		return true, 0
	}
	deficit := n - ent.tokens
	waitSecs := deficit / l.rate
	retry := time.Duration(math.Ceil(waitSecs * float64(time.Second)))
	if retry < time.Millisecond {
		retry = time.Millisecond
	}
	return false, retry
}

// Sweep evicts all entries idle for at least TTL as of now, returning the count removed.
func (l *BucketLimiter) Sweep(now time.Time) int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.sweepLocked(now)
}

func (l *BucketLimiter) sweepLocked(now time.Time) int {
	removed := 0
	for {
		back := l.lru.Back()
		if back == nil {
			break
		}
		ent := back.Value.(*bucketEntry)
		if now.Sub(ent.lastSeen) < l.ttl {
			// List is ordered by recency; all earlier elements are newer.
			break
		}
		delete(l.items, ent.key)
		l.lru.Remove(back)
		removed++
	}
	return removed
}

// Len returns the current number of tracked keys.
func (l *BucketLimiter) Len() int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return len(l.items)
}

// StartBackgroundSweep periodically invokes Sweep until ctx is cancelled.
func (l *BucketLimiter) StartBackgroundSweep(ctx context.Context, interval time.Duration) {
	if interval <= 0 {
		interval = time.Minute
	}
	go func() {
		ticker := time.NewTicker(interval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				l.Sweep(l.nowFn())
			}
		}
	}()
}
