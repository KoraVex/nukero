// Package roam keeps the tunnel's UDP socket usable when the Mac changes
// networks.
//
// On macOS an unconnected UDP socket keeps the route it learned in the
// network it was opened in: after a switch (home Wi-Fi -> phone hotspot) the
// engine keeps sending into the old network ("can't assign requested
// address" once, then silence) until the socket is reopened. Returning to the
// original network hides the fault, which is why sleep at home never showed
// it. wireguard-apple solves this by rebinding on every path change; this
// package does the same without root and without the netwatch daemon:
//
//   - a route-socket watcher reports IPv4 address and default-route changes
//     on physical interfaces (debounced: a switch emits a burst);
//   - a send that fails with a routing error is a second, rate-limited signal;
//   - a handshake initiation left unanswered is the backstop for a lost or
//     early event, with exponential backoff so a Mac with no network at all
//     does not rebind in a loop. An idle tunnel never triggers it: keepalives
//     are not answered by design, handshakes are.
package roam

import "time"

// Reason says why a rebind runs (logged).
type Reason string

const (
	ReasonNetwork   Reason = "network-change"
	ReasonSendError Reason = "send-error"
	ReasonStall     Reason = "handshake-unanswered"
)

// Config holds the timings of the Policy.
type Config struct {
	// Debounce is the quiet time after the last network event before rebinding.
	Debounce time.Duration
	// SendErrorInterval is the minimum spacing of send-error signals.
	SendErrorInterval time.Duration
	// StallAfter is how long a handshake initiation may stay unanswered
	// (counted from the later of the initiation and the last rebind).
	StallAfter time.Duration
	// BackoffMin and BackoffMax bound the spacing of consecutive stall rebinds.
	BackoffMin, BackoffMax time.Duration
}

// DefaultConfig is used by the daemon.
func DefaultConfig() Config {
	return Config{
		Debounce:          750 * time.Millisecond,
		SendErrorInterval: 3 * time.Second,
		StallAfter:        15 * time.Second,
		BackoffMin:        15 * time.Second,
		BackoffMax:        2 * time.Minute,
	}
}

// Policy decides when to rebind. It has no clock or goroutine of its own:
// every method takes the current time, so tests drive it deterministically.
type Policy struct {
	cfg Config

	pendingAt      time.Time // zero: nothing pending
	pendingReason  Reason
	lastSendError  time.Time
	lastRebind     time.Time
	stallBackoff   time.Duration // zero until the first stall rebind
	nextStallAt    time.Time
	lastUnanswered time.Time
}

// NewPolicy returns a Policy with the given timings.
func NewPolicy(cfg Config) *Policy { return &Policy{cfg: cfg} }

// NetworkChanged notes a relevant route-socket event; each one restarts the debounce.
func (p *Policy) NetworkChanged(now time.Time) {
	p.pendingAt = now.Add(p.cfg.Debounce)
	p.pendingReason = ReasonNetwork
}

// SendFailed notes a send that failed with a routing error. Signals closer
// than SendErrorInterval are dropped; an accepted one is debounced like a
// network event and never shortens a pending network debounce.
func (p *Policy) SendFailed(now time.Time) {
	if !p.lastSendError.IsZero() && now.Sub(p.lastSendError) < p.cfg.SendErrorInterval {
		return
	}
	p.lastSendError = now
	if !p.pendingAt.IsZero() {
		return
	}
	p.pendingAt = now.Add(p.cfg.Debounce)
	p.pendingReason = ReasonSendError
}

// Due reports whether a rebind should run now. unansweredSince is the time of
// the first handshake initiation not yet answered (zero when none is).
func (p *Policy) Due(now, unansweredSince time.Time) (Reason, bool) {
	// Retries retain their first initiation time. A different timestamp means
	// a response arrived, even when the idle state was shorter than one tick.
	if unansweredSince.IsZero() || !p.lastUnanswered.Equal(unansweredSince) {
		p.lastUnanswered = unansweredSince
		p.stallBackoff = 0
		p.nextStallAt = time.Time{}
	}
	if !p.pendingAt.IsZero() && !now.Before(p.pendingAt) {
		return p.pendingReason, true
	}
	if unansweredSince.IsZero() {
		return "", false
	}
	base := unansweredSince
	if p.lastRebind.After(base) {
		base = p.lastRebind
	}
	if now.Sub(base) >= p.cfg.StallAfter && !now.Before(p.nextStallAt) {
		return ReasonStall, true
	}
	return "", false
}

// HasPending reports whether a debounced network or send-error rebind is scheduled.
func (p *Policy) HasPending() bool {
	return !p.pendingAt.IsZero()
}

// Rebound records a rebind that ran (successful or not).
func (p *Policy) Rebound(now time.Time, reason Reason) {
	p.lastRebind = now
	p.pendingAt = time.Time{}
	p.pendingReason = ""
	if reason != ReasonStall {
		return
	}
	if p.stallBackoff == 0 {
		p.stallBackoff = p.cfg.BackoffMin
	} else {
		p.stallBackoff *= 2
		if p.stallBackoff > p.cfg.BackoffMax {
			p.stallBackoff = p.cfg.BackoffMax
		}
	}
	p.nextStallAt = now.Add(p.stallBackoff)
}

// NextCheckDelay returns how long Run should wait before re-evaluating Due.
// When a debounce or unanswered handshake is active it wakes close to the exact
// deadline; when completely idle it sleeps much longer (up to 2 s) to avoid
// burning CPU wakeups.
func (p *Policy) NextCheckDelay(now, unansweredSince time.Time) time.Duration {
	const (
		minDelay  = 10 * time.Millisecond
		idleDelay = 2 * time.Second
	)
	delay := idleDelay
	if p.cfg.StallAfter > 0 && p.cfg.StallAfter/4 < delay {
		delay = p.cfg.StallAfter / 4
	}
	if !p.pendingAt.IsZero() {
		d := p.pendingAt.Sub(now)
		if d < delay {
			delay = d
		}
	}
	if !unansweredSince.IsZero() {
		base := unansweredSince
		if p.lastRebind.After(base) {
			base = p.lastRebind
		}
		target := base.Add(p.cfg.StallAfter)
		if p.nextStallAt.After(target) {
			target = p.nextStallAt
		}
		d := target.Sub(now)
		if d < delay {
			delay = d
		}
	}
	if delay < minDelay {
		return minDelay
	}
	return delay
}
