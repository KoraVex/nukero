package roam

import (
	"context"
	"fmt"
	"net"
	"os"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
)

type fakeBind struct {
	conn.Bind
	err error
}

func (f fakeBind) Send([][]byte, conn.Endpoint) error { return f.err }

func TestNotifyingBindSignalsOnlyRouteErrors(t *testing.T) {
	routeErr := &net.OpError{Op: "write", Net: "udp4", Err: os.NewSyscallError("sendmsg", syscall.EADDRNOTAVAIL)}
	cases := []struct {
		err  error
		want bool
	}{
		{nil, false},
		{routeErr, true},
		{fmt.Errorf("wrapped: %w", syscall.ENETUNREACH), true},
		{syscall.EHOSTUNREACH, true},
		{syscall.ENETDOWN, true},
		{syscall.ENOBUFS, false},
		{net.ErrClosed, false},
	}
	for _, c := range cases {
		b := NewNotifyingBind(fakeBind{err: c.err})
		if got := b.Send(nil, nil); got != c.err {
			t.Fatalf("Send must return the inner error unchanged: %v", got)
		}
		select {
		case <-b.SendErrors():
			if !c.want {
				t.Errorf("%v: unexpected signal", c.err)
			}
		default:
			if c.want {
				t.Errorf("%v: no signal", c.err)
			}
		}
	}
}

func TestNotifyingBindNeverBlocks(t *testing.T) {
	b := NewNotifyingBind(fakeBind{err: syscall.EADDRNOTAVAIL})
	done := make(chan struct{})
	go func() {
		for i := 0; i < 1000; i++ {
			_ = b.Send(nil, nil)
		}
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("Send blocked on an unread signal channel")
	}
}

type fakeTunnel struct {
	mu          sync.Mutex
	rebinds     atomic.Int32
	unanswered  time.Time
	rebindNotes chan struct{}
}

func (f *fakeTunnel) Rebind() error {
	f.rebinds.Add(1)
	select {
	case f.rebindNotes <- struct{}{}:
	default:
	}
	return nil
}

func (f *fakeTunnel) UnansweredHandshakeSince() time.Time {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.unanswered
}

func TestRunRebindsOnceForABurstAndLogs(t *testing.T) {
	cfg := DefaultConfig()
	cfg.Debounce = 50 * time.Millisecond
	tun := &fakeTunnel{rebindNotes: make(chan struct{}, 4)}
	events := make(chan struct{}, 1)
	var logs atomic.Int32
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go Run(ctx, cfg, tun, events, nil, func(string, ...any) { logs.Add(1) })
	for i := 0; i < 5; i++ {
		select {
		case events <- struct{}{}:
		default:
		}
		time.Sleep(10 * time.Millisecond)
	}
	select {
	case <-tun.rebindNotes:
	case <-time.After(2 * time.Second):
		t.Fatal("no rebind after a network event")
	}
	time.Sleep(600 * time.Millisecond)
	if n := tun.rebinds.Load(); n != 1 {
		t.Fatalf("rebinds = %d, want 1", n)
	}
	if logs.Load() != 1 {
		t.Fatalf("each rebind is logged once, got %d", logs.Load())
	}
}

func TestRunSurvivesClosedWatcher(t *testing.T) {
	cfg := DefaultConfig()
	cfg.StallAfter = 100 * time.Millisecond
	tun := &fakeTunnel{rebindNotes: make(chan struct{}, 4), unanswered: time.Now()}
	events := make(chan struct{})
	close(events)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go Run(ctx, cfg, tun, events, nil, nil)
	select {
	case <-tun.rebindNotes:
	case <-time.After(3 * time.Second):
		t.Fatal("stall backstop must work without the route watcher")
	}
}
