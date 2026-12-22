package roam

import (
	"context"
	"errors"
	"syscall"
	"time"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
)

// isRouteError reports send errors that mean the socket's path is gone.
func isRouteError(err error) bool {
	for _, e := range []syscall.Errno{syscall.EADDRNOTAVAIL, syscall.ENETUNREACH, syscall.EHOSTUNREACH, syscall.ENETDOWN} {
		if errors.Is(err, e) {
			return true
		}
	}
	return false
}

// NotifyingBind wraps a Bind and signals, without blocking, every send that
// fails with a routing error. Send runs under the device's network lock, so
// the rebind itself must happen elsewhere (Run), never from here.
type NotifyingBind struct {
	conn.Bind
	signal chan struct{}
}

// NewNotifyingBind wraps b; read the signals from SendErrors.
func NewNotifyingBind(b conn.Bind) *NotifyingBind {
	return &NotifyingBind{Bind: b, signal: make(chan struct{}, 1)}
}

// SendErrors delivers coalesced routing-error signals.
func (b *NotifyingBind) SendErrors() <-chan struct{} { return b.signal }

// Send forwards to the wrapped Bind.
func (b *NotifyingBind) Send(bufs [][]byte, ep conn.Endpoint) error {
	err := b.Bind.Send(bufs, ep)
	if err != nil && isRouteError(err) {
		select {
		case b.signal <- struct{}{}:
		default:
		}
	}
	return err
}

// Tunnel is what Run needs from the running device.
type Tunnel interface {
	// Rebind reopens the UDP socket on a new ephemeral port; keys and
	// session survive and the server follows the new source address.
	Rebind() error
	// UnansweredHandshakeSince is the first handshake initiation not yet
	// answered, or zero.
	UnansweredHandshakeSince() time.Time
}

type handshakeStartNotifier interface {
	HandshakeStarted() <-chan struct{}
}

// Run applies the Policy until ctx ends. netEvents and sendErrors may be nil.
func Run(ctx context.Context, cfg Config, tun Tunnel, netEvents, sendErrors <-chan struct{}, logf func(string, ...any)) {
	if logf == nil {
		logf = func(string, ...any) {}
	}
	p := NewPolicy(cfg)

	var handshakeEvents <-chan struct{}
	if n, ok := tun.(handshakeStartNotifier); ok {
		handshakeEvents = n.HandshakeStarted()
	}

	var timer *time.Timer
	var timerCh <-chan time.Time

	stopTimer := func() {
		if timer != nil {
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
		}
		timerCh = nil
	}

	armTimer := func(now, unanswered time.Time) {
		if handshakeEvents != nil && !p.HasPending() && unanswered.IsZero() {
			stopTimer()
			return
		}
		d := p.NextCheckDelay(now, unanswered)
		if timer == nil {
			timer = time.NewTimer(d)
		} else {
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			timer.Reset(d)
		}
		timerCh = timer.C
	}
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()

	armTimer(time.Now(), tun.UnansweredHandshakeSince())

	for {
		select {
		case <-ctx.Done():
			return
		case _, ok := <-netEvents:
			if !ok {
				netEvents = nil // watcher gone: the stall backstop still runs
				continue
			}
			p.NetworkChanged(time.Now())
		case <-sendErrors:
			p.SendFailed(time.Now())
		case <-handshakeEvents:
		case <-timerCh:
		}
		now := time.Now()
		unanswered := tun.UnansweredHandshakeSince()
		if reason, due := p.Due(now, unanswered); due {
			if err := tun.Rebind(); err != nil {
				logf("awg: rebind (%s) failed: %v", reason, err)
			} else {
				logf("awg: socket rebound (%s)", reason)
			}
			p.Rebound(now, reason)
		}
		armTimer(time.Now(), tun.UnansweredHandshakeSince())
	}
}
