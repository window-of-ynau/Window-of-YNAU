package gate

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestTurnGate_PerUserAndPerTurnBeforeGlobalQueue(t *testing.T) {
	// Global limit = 1, long queueTimeout = 5s.
	// If per-user check happened AFTER global semaphore, the second request from
	// user-1 would block for 5s (deadlocking on its own slot) instead of failing immediately.
	g := NewTurnGate(1, 5*time.Second)

	p1, err := g.Acquire(context.Background(), "user-1", "turn-a")
	if err != nil {
		t.Fatalf("first acquire failed: %v", err)
	}
	defer p1.Release()

	// Same user, same turn -> ErrTurnInFlight immediately (well under 50ms).
	start := time.Now()
	_, err = g.Acquire(context.Background(), "user-1", "turn-a")
	if !errors.Is(err, ErrTurnInFlight) {
		t.Fatalf("expected ErrTurnInFlight, got %v", err)
	}
	if elapsed := time.Since(start); elapsed > 100*time.Millisecond {
		t.Fatalf("same-turn check blocked on global queue (%v)", elapsed)
	}

	// Same user, different turn -> ErrUserInFlight immediately.
	start = time.Now()
	_, err = g.Acquire(context.Background(), "user-1", "turn-b")
	if !errors.Is(err, ErrUserInFlight) {
		t.Fatalf("expected ErrUserInFlight, got %v", err)
	}
	if elapsed := time.Since(start); elapsed > 100*time.Millisecond {
		t.Fatalf("same-user check blocked on global queue (%v)", elapsed)
	}
}

func TestTurnGate_QueuedUserBlocksDuplicateRequestImmediately(t *testing.T) {
	// Global limit = 1 held by user-1.
	// user-2 enters the queue with a 2s timeout; while user-2 is waiting, a second
	// request from user-2 must immediately get ErrUserInFlight / ErrTurnInFlight.
	g := NewTurnGate(1, 2*time.Second)

	p1, err := g.Acquire(context.Background(), "user-1", "turn-1")
	if err != nil {
		t.Fatalf("user-1 acquire failed: %v", err)
	}

	user2Done := make(chan *Permit, 1)
	user2Err := make(chan error, 1)
	go func() {
		p, acquireErr := g.Acquire(context.Background(), "user-2", "turn-2a")
		if acquireErr != nil {
			user2Err <- acquireErr
			return
		}
		user2Done <- p
	}()

	// Wait briefly so user-2 is parked on the global semaphore.
	time.Sleep(30 * time.Millisecond)

	start := time.Now()
	_, dupErr := g.Acquire(context.Background(), "user-2", "turn-2b")
	if !errors.Is(dupErr, ErrUserInFlight) {
		t.Fatalf("expected ErrUserInFlight for queued user-2, got %v", dupErr)
	}
	if elapsed := time.Since(start); elapsed > 100*time.Millisecond {
		t.Fatalf("duplicate request for queued user blocked for %v", elapsed)
	}

	// Release user-1 so user-2 acquires cleanly.
	p1.Release()

	select {
	case err := <-user2Err:
		t.Fatalf("user-2 acquire failed after release: %v", err)
	case p2 := <-user2Done:
		p2.Release()
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for user-2 to acquire slot")
	}
}

func TestTurnGate_QueueTimeoutAndRollback(t *testing.T) {
	g := NewTurnGate(1, 50*time.Millisecond)

	p1, err := g.Acquire(context.Background(), "user-1", "turn-1")
	if err != nil {
		t.Fatalf("acquire p1: %v", err)
	}

	start := time.Now()
	_, err = g.Acquire(context.Background(), "user-2", "turn-2")
	if !errors.Is(err, ErrServerBusy) {
		t.Fatalf("expected ErrServerBusy, got %v", err)
	}
	if elapsed := time.Since(start); elapsed < 35*time.Millisecond {
		t.Fatalf("expected bounded queue wait, returned too fast: %v", elapsed)
	}

	// After p1 releases, user-2 must be able to acquire (proving reservation rolled back).
	p1.Release()
	p2, err := g.Acquire(context.Background(), "user-2", "turn-2")
	if err != nil {
		t.Fatalf("expected user-2 retry to succeed after rollback, got %v", err)
	}
	p2.Release()
}

func TestTurnGate_ContextCancelAndRollback(t *testing.T) {
	g := NewTurnGate(1, 5*time.Second)

	p1, err := g.Acquire(context.Background(), "user-1", "turn-1")
	if err != nil {
		t.Fatalf("acquire p1: %v", err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Millisecond)
	defer cancel()

	_, err = g.Acquire(ctx, "user-2", "turn-2")
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected context.DeadlineExceeded, got %v", err)
	}

	// Release p1 and verify user-2 was properly rolled back.
	p1.Release()
	p2, err := g.Acquire(context.Background(), "user-2", "turn-2")
	if err != nil {
		t.Fatalf("user-2 acquire after ctx cancel rollback failed: %v", err)
	}
	p2.Release()
}

func TestTurnGate_IdempotentReleaseAndConcurrency(t *testing.T) {
	g := NewTurnGate(4, 200*time.Millisecond)

	p, err := g.Acquire(context.Background(), "u1", "t1")
	if err != nil {
		t.Fatalf("acquire: %v", err)
	}
	if g.InFlight() != 1 {
		t.Fatalf("expected InFlight=1, got %d", g.InFlight())
	}

	// Multiple concurrent releases must be completely safe and only decrement once.
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			p.Release()
		}()
	}
	wg.Wait()

	if g.InFlight() != 0 {
		t.Fatalf("expected InFlight=0 after idempotent releases, got %d", g.InFlight())
	}

	// Nil permit release must not panic.
	var nilPermit *Permit
	nilPermit.Release()

	// Validation check.
	if _, err := g.Acquire(context.Background(), "", "t1"); !errors.Is(err, ErrInvalidIdentity) {
		t.Fatalf("expected ErrInvalidIdentity for empty user, got %v", err)
	}
	if _, err := g.Acquire(context.Background(), "u1", ""); !errors.Is(err, ErrInvalidIdentity) {
		t.Fatalf("expected ErrInvalidIdentity for empty turn, got %v", err)
	}

	// High-concurrency stress test verifying global cap is never exceeded.
	var active atomic.Int32
	var maxSeen atomic.Int32
	for i := 0; i < 32; i++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			permit, acquireErr := g.Acquire(context.Background(), fmt.Sprintf("user-%d", id), "turn-1")
			if acquireErr != nil {
				return
			}
			cur := active.Add(1)
			for {
				prev := maxSeen.Load()
				if cur <= prev || maxSeen.CompareAndSwap(prev, cur) {
					break
				}
			}
			time.Sleep(5 * time.Millisecond)
			active.Add(-1)
			permit.Release()
		}(i)
	}
	wg.Wait()

	if maxSeen.Load() > 4 {
		t.Fatalf("global concurrency cap exceeded: maxSeen=%d, limit=4", maxSeen.Load())
	}
	if g.InFlight() != 0 {
		t.Fatalf("expected InFlight=0 after stress test, got %d", g.InFlight())
	}
}
