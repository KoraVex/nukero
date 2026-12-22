package roam

import (
	"testing"
	"time"
)

var t0 = time.Unix(1_800_000_000, 0)

func at(d time.Duration) time.Time { return t0.Add(d) }

func testConfig() Config { return DefaultConfig() }

func TestBurstOfNetworkEventsRebindsOnceAfterQuiet(t *testing.T) {
	p := NewPolicy(testConfig())
	for i := 0; i < 8; i++ {
		p.NetworkChanged(at(time.Duration(i) * 100 * time.Millisecond))
	}
	last := at(700 * time.Millisecond)
	if _, ok := p.Due(last.Add(700*time.Millisecond), time.Time{}); ok {
		t.Fatal("rebind before the burst went quiet")
	}
	reason, ok := p.Due(last.Add(750*time.Millisecond), time.Time{})
	if !ok || reason != ReasonNetwork {
		t.Fatalf("Due = %q,%v; want network-change", reason, ok)
	}
	p.Rebound(last.Add(750*time.Millisecond), reason)
	if _, ok := p.Due(last.Add(10*time.Second), time.Time{}); ok {
		t.Fatal("a burst must produce exactly one rebind")
	}
}

func TestSendErrorsAreRateLimited(t *testing.T) {
	p := NewPolicy(testConfig())
	p.SendFailed(at(0))
	if r, ok := p.Due(at(time.Second), time.Time{}); !ok || r != ReasonSendError {
		t.Fatalf("Due = %q,%v; want send-error", r, ok)
	}
	p.Rebound(at(time.Second), ReasonSendError)
	p.SendFailed(at(2 * time.Second)) // within 3 s of the last accepted signal
	if _, ok := p.Due(at(5*time.Second), time.Time{}); ok {
		t.Fatal("send errors closer than SendErrorInterval must be dropped")
	}
	p.SendFailed(at(3500 * time.Millisecond))
	if _, ok := p.Due(at(4500*time.Millisecond), time.Time{}); !ok {
		t.Fatal("a send error after the interval must rebind")
	}
}

func TestSendErrorNeverShortensNetworkDebounce(t *testing.T) {
	p := NewPolicy(testConfig())
	p.NetworkChanged(at(0))
	p.SendFailed(at(100 * time.Millisecond))
	if r, ok := p.Due(at(750*time.Millisecond), time.Time{}); !ok || r != ReasonNetwork {
		t.Fatalf("Due = %q,%v; want network-change at the network deadline", r, ok)
	}
}

func TestIdleTunnelNeverRebinds(t *testing.T) {
	// No handshake outstanding (idle, keepalives only): nothing for hours.
	p := NewPolicy(testConfig())
	for s := 0; s < 4*3600; s += 5 {
		if _, ok := p.Due(at(time.Duration(s)*time.Second), time.Time{}); ok {
			t.Fatalf("idle tunnel rebound at %ds", s)
		}
	}
}

func TestAnsweredHandshakeNeverTriggersStall(t *testing.T) {
	p := NewPolicy(testConfig())
	// A rekey initiation answered within a second.
	if _, ok := p.Due(at(500*time.Millisecond), at(0)); ok {
		t.Fatal("a fresh initiation is not a stall")
	}
	if _, ok := p.Due(at(20*time.Second), time.Time{}); ok {
		t.Fatal("answered handshake must not rebind")
	}
}

func TestUnansweredHandshakeBacksOffExponentially(t *testing.T) {
	p := NewPolicy(testConfig())
	since := at(0) // no network at all: initiations never answered
	var rebinds []time.Duration
	for ms := 0; ms <= 10*60*1000; ms += 250 {
		now := at(time.Duration(ms) * time.Millisecond)
		if r, ok := p.Due(now, since); ok {
			if r != ReasonStall {
				t.Fatalf("reason %q", r)
			}
			p.Rebound(now, r)
			rebinds = append(rebinds, now.Sub(t0))
		}
	}
	want := []time.Duration{15 * time.Second, 30 * time.Second, 60 * time.Second, 120 * time.Second, 240 * time.Second, 360 * time.Second}
	if len(rebinds) < len(want) {
		t.Fatalf("rebinds = %v", rebinds)
	}
	for i, w := range want {
		if rebinds[i] != w {
			t.Fatalf("rebind %d at %v, want %v (all: %v)", i, rebinds[i], w, rebinds)
		}
	}
	for i := 1; i < len(rebinds); i++ {
		if gap := rebinds[i] - rebinds[i-1]; gap > 2*time.Minute {
			t.Fatalf("gap %v exceeds BackoffMax", gap)
		}
	}
}

func TestBackoffResetsOnceHandshakesAreAnswered(t *testing.T) {
	p := NewPolicy(testConfig())
	p.Rebound(at(15*time.Second), ReasonStall)
	p.Rebound(at(45*time.Second), ReasonStall) // backoff now 30 s
	p.Due(at(50*time.Second), time.Time{})     // answered again
	since := at(100 * time.Second)
	if _, ok := p.Due(at(114*time.Second), since); ok {
		t.Fatal("stall before StallAfter")
	}
	if r, ok := p.Due(at(115*time.Second), since); !ok || r != ReasonStall {
		t.Fatal("backoff must restart from BackoffMin after recovery")
	}
}

func TestNetworkRebindRestartsStallClock(t *testing.T) {
	p := NewPolicy(testConfig())
	since := at(0)
	p.NetworkChanged(at(10 * time.Second))
	r, ok := p.Due(at(10*time.Second+750*time.Millisecond), since)
	if !ok || r != ReasonNetwork {
		t.Fatalf("Due = %q,%v", r, ok)
	}
	p.Rebound(at(10*time.Second+750*time.Millisecond), r)
	// The old initiation is now 15 s old, but the fresh socket gets its own 15 s.
	if _, ok := p.Due(at(16*time.Second), since); ok {
		t.Fatal("stall fired right after a network rebind")
	}
	if _, ok := p.Due(at(25*time.Second+750*time.Millisecond), since); !ok {
		t.Fatal("stall must fire 15 s after the rebind if still unanswered")
	}
}

func TestNewStallAfterUnobservedResponse(t *testing.T) {
	p := NewPolicy(testConfig())
	for _, sec := range []int{15, 30, 60} {
		now := at(time.Duration(sec) * time.Second)
		if _, ok := p.Due(now, t0); !ok {
			t.Fatalf("expected stall at %d", sec)
		}
		p.Rebound(now, ReasonStall)
	}
	// An answer and a new initiation both arrived between ticks.
	since := at(61 * time.Second)
	if _, ok := p.Due(since, since); ok {
		t.Fatal("premature stall")
	}
	if _, ok := p.Due(since.Add(15*time.Second), since); !ok {
		t.Fatal("new stall inherited backoff")
	}
}
