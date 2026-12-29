package gate

import (
	"context"
	"errors"
	"sync"
	"testing"
	"time"
)

func TestTurnGate_ConfigClampingAndGetters(t *testing.T) {
	g := NewTurnGate(0, -50*time.Millisecond)
	if g.Limit() != defaultLimit {
		t.Fatalf("Limit() = %d, want default %d", g.Limit(), defaultLimit)
	}
	if g.QueueTimeout() != 0 {
		t.Fatalf("QueueTimeout() = %v, want 0", g.QueueTimeout())
	}

	gNeg := NewTurnGate(-10, 25*time.Millisecond)
	if gNeg.Limit() != defaultLimit {
		t.Fatalf("negative limit should clamp to %d, got %d", defaultLimit, gNeg.Limit())
	}
	if gNeg.QueueTimeout() != 25*time.Millisecond {
		t.Fatalf("QueueTimeout() = %v, want 25ms", gNeg.QueueTimeout())
	}
}

func TestTurnGate_NonBlockingZeroTimeout(t *testing.T) {
	g := NewTurnGate(1, 0)

	p1, err := g.Acquire(context.Background(), "u1", "t1")
	if err != nil {
		t.Fatalf("Acquire p1: %v", err)
	}
	defer p1.Release()

	start := time.Now()
	_, err = g.Acquire(context.Background(), "u2", "t2")
	if !errors.Is(err, ErrServerBusy) {
		t.Fatalf("expected ErrServerBusy, got %v", err)
	}
	if elapsed := time.Since(start); elapsed > 50*time.Millisecond {
		t.Fatalf("zero timeout blocked unexpectedly: %v", elapsed)
	}

	// Ensure u2 reservation was rolled back even on zero-timeout rejection.
	p1.Release()
	p2, err := g.Acquire(context.Background(), "u2", "t2")
	if err != nil {
		t.Fatalf("u2 retry after release failed: %v", err)
	}
	p2.Release()
}

func TestTurnGate_PreCanceledContextAndQueuedCancel(t *testing.T) {
	g := NewTurnGate(1, 2*time.Second)

	// Pre-canceled context must fail immediately without occupying global slot or user map.
	preCtx, preCancel := context.WithCancel(context.Background())
	preCancel()
	if _, err := g.Acquire(preCtx, "u1", "t1"); !errors.Is(err, context.Canceled) {
		t.Fatalf("pre-canceled Acquire expected context.Canceled, got %v", err)
	}
	if g.InFlight() != 0 {
		t.Fatalf("InFlight() = %d, want 0", g.InFlight())
	}

	// u1 can still acquire normally with a valid context.
	p1, err := g.Acquire(context.Background(), "u1", "t1")
	if err != nil {
		t.Fatalf("Acquire p1 after pre-canceled: %v", err)
	}

	// u2 enters queue, then its context is explicitly canceled.
	qCtx, qCancel := context.WithCancel(context.Background())
	errCh := make(chan error, 1)
	go func() {
		_, acquireErr := g.Acquire(qCtx, "u2", "t2")
		errCh <- acquireErr
	}()

	time.Sleep(25 * time.Millisecond)
	qCancel()

	select {
	case err := <-errCh:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("queued cancel expected context.Canceled, got %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for canceled queued Acquire")
	}

	p1.Release()
	p2, err := g.Acquire(context.Background(), "u2", "t2")
	if err != nil {
		t.Fatalf("u2 Acquire after queued cancel rollback failed: %v", err)
	}
	p2.Release()
}

func TestTurnGate_PerUserVsDifferentUsersAndDoubleRelease(t *testing.T) {
	g := NewTurnGate(2, 50*time.Millisecond)

	p1, err := g.Acquire(context.Background(), "u1", "shared-turn-id")
	if err != nil {
		t.Fatalf("u1 Acquire: %v", err)
	}

	// Same turnID for a DIFFERENT user is allowed (exclusivity is per-user).
	p2, err := g.Acquire(context.Background(), "u2", "shared-turn-id")
	if err != nil {
		t.Fatalf("u2 Acquire with same turnID failed: %v", err)
	}

	// Same (u1, shared-turn-id) -> ErrTurnInFlight; same u1 different turn -> ErrUserInFlight.
	if _, err := g.Acquire(context.Background(), "u1", "shared-turn-id"); !errors.Is(err, ErrTurnInFlight) {
		t.Fatalf("expected ErrTurnInFlight, got %v", err)
	}
	if _, err := g.Acquire(context.Background(), "u1", "other-turn"); !errors.Is(err, ErrUserInFlight) {
		t.Fatalf("expected ErrUserInFlight, got %v", err)
	}

	// Double release (serial and concurrent) must be idempotent and never panic or underflow.
	p1.Release()
	p1.Release()
	var wg sync.WaitGroup
	for i := 0; i < 4; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			p2.Release()
		}()
	}
	wg.Wait()
	(&Permit{}).Release()

	if g.InFlight() != 0 {
		t.Fatalf("InFlight() = %d, want 0", g.InFlight())
	}

	// Re-acquiring the exact same (u1, shared-turn-id) succeeds after release.
	p1Again, err := g.Acquire(context.Background(), "u1", "shared-turn-id")
	if err != nil {
		t.Fatalf("re-acquire after release failed: %v", err)
	}
	p1Again.Release()
}
