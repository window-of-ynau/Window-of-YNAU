package gate

import (
	"context"
	"errors"
	"sync"
	"time"
)

const defaultLimit = 50

var (
	// ErrUserInFlight is returned when the user already has another turn in flight.
	ErrUserInFlight = errors.New("gate: user already has a turn in flight")
	// ErrTurnInFlight is returned when the same (user_id, turn_id) is already in flight.
	ErrTurnInFlight = errors.New("gate: turn is already in flight")
	// ErrServerBusy is returned when the global concurrency limit cannot be acquired within QueueTimeout.
	ErrServerBusy = errors.New("gate: server concurrency limit reached")
	// ErrInvalidIdentity is returned when userID or turnID is empty.
	ErrInvalidIdentity = errors.New("gate: user_id and turn_id are required")
)

// TurnGate enforces both a global concurrency limit and per-user / per-turn
// exclusivity. Per-user occupancy is checked and reserved BEFORE waiting on
// the global semaphore so a busy user can never occupy a waiter slot or
// deadlock the global queue.
type TurnGate struct {
	limit        int
	queueTimeout time.Duration
	sem          chan struct{}

	mu       sync.Mutex
	inFlight map[string]string // userID -> turnID
}

// Permit represents an active concurrency slot held by a single (userID, turnID).
type Permit struct {
	gate   *TurnGate
	userID string
	turnID string
	once   sync.Once
}

// NewTurnGate constructs a TurnGate with the given global concurrency limit
// and bounded queue wait timeout. If limit <= 0, defaultLimit (50) is used.
// If queueTimeout < 0, it is clamped to 0 (non-blocking).
func NewTurnGate(limit int, queueTimeout time.Duration) *TurnGate {
	if limit <= 0 {
		limit = defaultLimit
	}
	if queueTimeout < 0 {
		queueTimeout = 0
	}
	return &TurnGate{
		limit:        limit,
		queueTimeout: queueTimeout,
		sem:          make(chan struct{}, limit),
		inFlight:     make(map[string]string),
	}
}

// Limit returns the configured global concurrency limit.
func (g *TurnGate) Limit() int {
	return g.limit
}

// QueueTimeout returns the configured queue wait timeout.
func (g *TurnGate) QueueTimeout() time.Duration {
	return g.queueTimeout
}

// InFlight returns the number of currently active global semaphore slots.
func (g *TurnGate) InFlight() int {
	return len(g.sem)
}

// Acquire checks per-user and per-turn occupancy first, then acquires a global
// concurrency slot within QueueTimeout or until ctx is canceled.
func (g *TurnGate) Acquire(ctx context.Context, userID, turnID string) (*Permit, error) {
	if userID == "" || turnID == "" {
		return nil, ErrInvalidIdentity
	}

	// CRITICAL: Check and reserve per-user / per-turn occupancy BEFORE touching
	// the global semaphore. This prevents an already-busy user from queuing on
	// the global semaphore or self-deadlocking when the server is saturated.
	g.mu.Lock()
	if activeTurn, busy := g.inFlight[userID]; busy {
		g.mu.Unlock()
		if activeTurn == turnID {
			return nil, ErrTurnInFlight
		}
		return nil, ErrUserInFlight
	}
	if err := ctx.Err(); err != nil {
		g.mu.Unlock()
		return nil, err
	}
	g.inFlight[userID] = turnID
	g.mu.Unlock()

	rollback := func() {
		g.mu.Lock()
		if g.inFlight[userID] == turnID {
			delete(g.inFlight, userID)
		}
		g.mu.Unlock()
	}

	// Fast path: acquire immediately if a global slot is available.
	select {
	case g.sem <- struct{}{}:
		return &Permit{gate: g, userID: userID, turnID: turnID}, nil
	default:
	}

	if g.queueTimeout == 0 {
		rollback()
		return nil, ErrServerBusy
	}

	timer := time.NewTimer(g.queueTimeout)
	defer timer.Stop()

	select {
	case g.sem <- struct{}{}:
		return &Permit{gate: g, userID: userID, turnID: turnID}, nil
	case <-ctx.Done():
		rollback()
		return nil, ctx.Err()
	case <-timer.C:
		rollback()
		return nil, ErrServerBusy
	}
}

// Release frees the user occupancy and global concurrency slot.
// Release is idempotent and safe to call multiple times or on a nil Permit.
func (p *Permit) Release() {
	if p == nil || p.gate == nil {
		return
	}
	p.once.Do(func() {
		p.gate.mu.Lock()
		if p.gate.inFlight[p.userID] == p.turnID {
			delete(p.gate.inFlight, p.userID)
		}
		p.gate.mu.Unlock()
		<-p.gate.sem
	})
}
