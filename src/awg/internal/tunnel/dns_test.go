package tunnel

import (
	"context"
	"testing"
	"time"

	"nukero.local/awg/internal/bind"
	"nukero.local/awg/internal/config"
	"nukero.local/awg/internal/testnet"
)

func TestTunnelDNS(t *testing.T) {
	pair := testnet.NewPair(t)
	v, err := config.Validate(pair.Client)
	if err != nil {
		t.Fatal(err)
	}
	tun, err := Start(v, bind.NewDefault(), Options{})
	if err != nil {
		t.Fatal(err)
	}
	defer tun.Close()
	for _, tc := range []struct {
		name  string
		valid bool
	}{
		{"alias", true}, {"truncated", true}, {"wrong-id", false}, {"wrong-question", false}, {"foreign", false}, {"cycle", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			ips, err := tun.Network().LookupHost(ctx, tc.name+".example.com")
			if tc.valid {
				if err != nil || len(ips) != 1 || ips[0] != testnet.ServerIP {
					t.Fatalf("unexpected answer %v %v", ips, err)
				}
			} else if err == nil || len(ips) != 0 {
				t.Fatalf("accepted %v", ips)
			}
		})
	}
	if pair.DNSUDP.Load() != 6 || pair.DNSTCP.Load() != 1 {
		t.Errorf("UDP=%d TCP=%d", pair.DNSUDP.Load(), pair.DNSTCP.Load())
	}
	for _, cancelEarly := range []bool{false, true} {
		ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
		if cancelEarly {
			cancel()
		}
		start := time.Now()
		_, err := tun.Network().LookupHost(ctx, "silent.example.com")
		cancel()
		if err == nil || time.Since(start) > time.Second {
			t.Errorf("unbounded wait or unexpected success %v", err)
		}
	}
	if pair.DNSUDP.Load() != 7 {
		t.Error("canceled query should not be sent")
	}
}

func TestDNSAttemptBudgetAndCancellation(t *testing.T) {
	pair := testnet.NewPair(t)
	// Both slots use the same local listener so the test observes every attempt.
	pair.Client.Interface.DNS = []string{testnet.ServerIP, testnet.ServerIP}
	v, err := config.Validate(pair.Client)
	if err != nil {
		t.Fatal(err)
	}
	tun, err := Start(v, bind.NewDefault(), Options{})
	if err != nil {
		t.Fatal(err)
	}
	defer tun.Close()
	// Measure the resolver budget separately from startup. Under -race the
	// initial handshake can outlast the entire one-second DNS deadline.
	ready, stop := context.WithTimeout(context.Background(), 10*time.Second)
	_, err = tun.WaitHandshake(ready)
	stop()
	if err != nil {
		t.Fatalf("test tunnel did not complete its handshake: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	start := time.Now()
	_, err = tun.Network().LookupHost(ctx, "silent.example.com")
	cancel()
	if err == nil || time.Since(start) > 2*time.Second || pair.DNSUDP.Load() != 2 {
		t.Fatalf("expected two attempts before deadline, got %d: %v", pair.DNSUDP.Load(), err)
	}

	ctx, cancel = context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() { _, err := tun.Network().LookupHost(ctx, "silent.example.com"); done <- err }()
	deadline := time.Now().Add(time.Second)
	for pair.DNSUDP.Load() != 3 && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	cancel()
	select {
	case err := <-done:
		if err != context.Canceled || pair.DNSUDP.Load() != 3 {
			t.Fatalf("cancel after request: %v, attempts %d", err, pair.DNSUDP.Load())
		}
	case <-time.After(time.Second):
		t.Fatal("cancellation did not interrupt pending DNS read")
	}
}
