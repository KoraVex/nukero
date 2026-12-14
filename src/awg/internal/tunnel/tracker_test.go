package tunnel

import (
	"testing"
	"time"
)

func TestTrackerKeepsFirstUnansweredInitiation(t *testing.T) {
	h := &handshakeTracker{}
	tun := &Tunnel{hs: h}
	if !tun.UnansweredHandshakeSince().IsZero() {
		t.Fatal("nothing outstanding at start")
	}
	h.verbosef(fmtSendInitiation)
	first := tun.UnansweredHandshakeSince()
	if first.IsZero() {
		t.Fatal("initiation not tracked")
	}
	time.Sleep(5 * time.Millisecond)
	h.verbosef(fmtSendInitiation) // retry 5 s later in real life
	if got := tun.UnansweredHandshakeSince(); !got.Equal(first) {
		t.Fatalf("retry moved the start: %v -> %v", first, got)
	}
	// A response in the same clock tick as the send would measure 0, so
	// leave a known gap and require at least that much.
	const gap = 2 * time.Millisecond
	time.Sleep(gap)
	h.verbosef(fmtReceiveResponse)
	if !tun.UnansweredHandshakeSince().IsZero() {
		t.Fatal("response must clear the outstanding initiation")
	}
	if got := h.rtt(); got < gap {
		t.Fatalf("RTT not measured from the last initiation: %v < %v", got, gap)
	}
	h.verbosef("%v - Sending keepalive packet") // keepalives are never answered
	if !tun.UnansweredHandshakeSince().IsZero() {
		t.Fatal("keepalives must not count as unanswered handshakes")
	}
}
