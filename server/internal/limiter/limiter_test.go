package limiter

import (
	"fmt"
	"net/http"
	"net/netip"
	"sync"
	"testing"
	"time"
)

func mustPrefix(t *testing.T, s string) netip.Prefix {
	t.Helper()
	p, err := netip.ParsePrefix(s)
	if err != nil {
		t.Fatalf("ParsePrefix(%q): %v", s, err)
	}
	return p
}

func TestExtractClientIPAntiSpoofing(t *testing.T) {
	trusted := []netip.Prefix{
		mustPrefix(t, "10.0.0.0/8"),
		mustPrefix(t, "127.0.0.1/32"),
	}

	// 1. Untrusted peer tries to spoof X-Forwarded-For -> MUST ignore XFF and return peer IP.
	reqUntrusted, _ := http.NewRequest(http.MethodPost, "/login", nil)
	reqUntrusted.RemoteAddr = "198.51.100.7:54321"
	reqUntrusted.Header.Set("X-Forwarded-For", "1.1.1.1, 2.2.2.2")
	if got := ExtractClientIP(reqUntrusted, trusted); got.String() != "198.51.100.7" {
		t.Fatalf("untrusted peer got %v, want 198.51.100.7", got)
	}

	// 2. Trusted proxy with spoofed leftmost IP -> MUST pick rightmost untrusted IP!
	reqSpoofLeft, _ := http.NewRequest(http.MethodPost, "/login", nil)
	reqSpoofLeft.RemoteAddr = "10.0.0.1:443"
	reqSpoofLeft.Header.Set("X-Forwarded-For", "9.9.9.9, 203.0.113.42, 10.0.0.5")
	if got := ExtractClientIP(reqSpoofLeft, trusted); got.String() != "203.0.113.42" {
		t.Fatalf("trusted proxy with spoofed left got %v, want 203.0.113.42", got)
	}

	// 3. Multiple X-Forwarded-For headers combined in order.
	reqMultiHdr, _ := http.NewRequest(http.MethodPost, "/login", nil)
	reqMultiHdr.RemoteAddr = "[::ffff:127.0.0.1]:8080"
	reqMultiHdr.Header.Add("X-Forwarded-For", "8.8.8.8")
	reqMultiHdr.Header.Add("X-Forwarded-For", "192.0.2.55, 10.1.2.3")
	if got := ExtractClientIP(reqMultiHdr, trusted); got.String() != "192.0.2.55" {
		t.Fatalf("multi-header XFF got %v, want 192.0.2.55", got)
	}

	// 4. Malformed rightmost hop falls back safely to peer instead of trusting spoofed left.
	reqMalformed, _ := http.NewRequest(http.MethodPost, "/login", nil)
	reqMalformed.RemoteAddr = "10.0.0.2:1234"
	reqMalformed.Header.Set("X-Forwarded-For", "1.2.3.4, not-an-ip")
	if got := ExtractClientIP(reqMalformed, trusted); got.String() != "10.0.0.2" {
		t.Fatalf("malformed rightmost hop got %v, want 10.0.0.2", got)
	}

	// 5. No trusted proxies configured -> always returns peer.
	reqNoTrusted, _ := http.NewRequest(http.MethodPost, "/login", nil)
	reqNoTrusted.RemoteAddr = "127.0.0.1:9999"
	reqNoTrusted.Header.Set("X-Forwarded-For", "203.0.113.9")
	if got := ExtractClientIP(reqNoTrusted, nil); got.String() != "127.0.0.1" {
		t.Fatalf("no trusted proxies got %v, want 127.0.0.1", got)
	}
}

func TestBucketLimiterRateBurstSweepAndMaxKeys(t *testing.T) {
	now := time.Date(2026, 7, 1, 0, 0, 0, 0, time.UTC)
	var mu sync.Mutex
	clock := func() time.Time {
		mu.Lock()
		defer mu.Unlock()
		return now
	}
	advance := func(d time.Duration) {
		mu.Lock()
		now = now.Add(d)
		mu.Unlock()
	}

	lim := NewBucketLimiter(Config{
		Rate:    2, // 2 tokens/sec
		Burst:   3,
		TTL:     10 * time.Second,
		MaxKeys: 5,
		Now:     clock,
	})

	// Consume burst of 3.
	for i := 0; i < 3; i++ {
		if !lim.Allow("ip1") {
			t.Fatalf("expected token %d to be allowed", i+1)
		}
	}
	if ok, retry := lim.AllowWithRetry("ip1"); ok || retry <= 0 {
		t.Fatalf("expected 4th immediate request denied with positive retry, got (%v, %v)", ok, retry)
	}

	// Advance 500ms -> +1 token refilled.
	advance(500 * time.Millisecond)
	if !lim.Allow("ip1") {
		t.Fatalf("expected refilled token after 500ms")
	}

	// Enforce MaxKeys bound under flood of random keys.
	for i := 0; i < 50; i++ {
		lim.Allow(fmt.Sprintf("flood-%d", i))
	}
	if lim.Len() > 5 {
		t.Fatalf("Len() = %d, exceeded MaxKeys=5", lim.Len())
	}

	// Advance past TTL and sweep -> 0 keys remain.
	advance(11 * time.Second)
	evicted := lim.Sweep(clock())
	if evicted != 5 || lim.Len() != 0 {
		t.Fatalf("Sweep evicted=%d len=%d, want 5 and 0", evicted, lim.Len())
	}
}

func TestBucketLimiterConcurrencyRace(t *testing.T) {
	lim := NewBucketLimiter(Config{
		Rate:    100,
		Burst:   10,
		TTL:     time.Minute,
		MaxKeys: 32,
	})
	var wg sync.WaitGroup
	for g := 0; g < 16; g++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for i := 0; i < 100; i++ {
				lim.Allow(fmt.Sprintf("k-%d-%d", id%4, i%40))
				if i%25 == 0 {
					lim.Sweep(time.Now())
				}
			}
		}(g)
	}
	wg.Wait()
	if lim.Len() > 32 {
		t.Fatalf("Len() = %d exceeded MaxKeys=32", lim.Len())
	}
}
