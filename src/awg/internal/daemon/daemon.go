// Package daemon wires the tunnel and the proxy front-ends together: it is
// the body of `vpnguard-awg run`, kept importable for end-to-end tests.
package daemon

import (
	"context"
	"fmt"
	"net"
	"os"
	"time"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"

	"vpnguard.local/awg/internal/config"
	"vpnguard.local/awg/internal/httpproxy"
	"vpnguard.local/awg/internal/roam"
	"vpnguard.local/awg/internal/socks5"
	"vpnguard.local/awg/internal/status"
	"vpnguard.local/awg/internal/tunnel"
	"vpnguard.local/awg/internal/upstream"
)

// Limits shared by both front-ends.
const (
	MaxTCPConns    = 4096
	MaxUDPFlows    = 1024
	StatusInterval = 5 * time.Second
	// DefaultKeepalive is used when the profile sets none: a client behind
	// NAT needs it, and it makes the first handshake happen at start-up.
	DefaultKeepalive = "25"
)

// Options tune Run (tests use a custom bind and short intervals).
type Options struct {
	Bind           conn.Bind
	StatusInterval time.Duration
	ErrorLog       func(format string, args ...any)
	// Ready, if set, is closed once all listeners accept connections.
	Ready chan<- struct{}
	// NetworkEvents replaces the route-socket watcher (tests); nil watches
	// the real route socket.
	NetworkEvents <-chan struct{}
	// Roam overrides the roaming timings (tests); zero uses roam.DefaultConfig.
	Roam roam.Config
}

// Run serves until ctx is cancelled. Listener or tunnel failures are
// returned immediately (launchd restarts the daemon).
func Run(ctx context.Context, v *config.Validated, opts Options) error {
	logf := opts.ErrorLog
	if logf == nil {
		logf = func(string, ...any) {}
	}
	bind := opts.Bind
	if bind == nil {
		bind = conn.NewDefaultBind()
	}
	interval := opts.StatusInterval
	if interval <= 0 {
		interval = StatusInterval
	}

	// Listeners first: a port conflict must fail before any packet is sent.
	var lc net.ListenConfig
	socksLn, err := lc.Listen(ctx, "tcp4", v.SocksAddr.String())
	if err != nil {
		return fmt.Errorf("listen socks: %w", err)
	}
	defer socksLn.Close()
	udpPC, err := lc.ListenPacket(ctx, "udp4", v.SocksAddr.String())
	if err != nil {
		return fmt.Errorf("listen socks udp: %w", err)
	}
	udpConn := udpPC.(*net.UDPConn)
	defer udpConn.Close()
	httpLn, err := lc.Listen(ctx, "tcp4", v.HTTPAddr.String())
	if err != nil {
		return fmt.Errorf("listen http: %w", err)
	}
	defer httpLn.Close()

	uopts := config.UAPIOptions{}
	if v.Raw.Peer.PersistentKeepalive == "" {
		uopts.ForceKeepalive = DefaultKeepalive
	}
	nbind := roam.NewNotifyingBind(bind)
	tun, err := tunnel.Start(v, nbind, tunnel.Options{UAPI: uopts, ErrorLog: logf})
	if err != nil {
		return err
	}
	defer tun.Close()

	// Keep the UDP socket on the current network across Wi-Fi switches.
	roamCtx, roamCancel := context.WithCancel(ctx)
	netEvents := opts.NetworkEvents
	if netEvents == nil {
		if netEvents, err = roam.Watch(roamCtx); err != nil {
			logf("awg: route watcher unavailable, relying on handshake backstop: %v", err)
		}
	}
	roamCfg := opts.Roam
	if roamCfg == (roam.Config{}) {
		roamCfg = roam.DefaultConfig()
	}
	roamDone := make(chan struct{})
	go func() {
		defer close(roamDone)
		roam.Run(roamCtx, roamCfg, tun, netEvents, nbind.SendErrors(), logf)
	}()
	// Stop roaming before the tunnel closes, whatever ends Run.
	defer func() { roamCancel(); <-roamDone }()

	dialer := &upstream.Dialer{Net: tun.Network()}
	budget := upstream.NewLimiter(MaxTCPConns)
	socks := &socks5.Server{Dialer: dialer, Conns: budget, MaxFlows: MaxUDPFlows, ErrorLog: logf}
	socks.Serve(socksLn, udpConn)
	defer socks.Close()
	hp := &httpproxy.Server{Dialer: dialer, Conns: budget}
	hp.Serve(httpLn)
	defer hp.Close()

	if opts.Ready != nil {
		close(opts.Ready)
	}

	publish := func(up bool) {
		st := status.Status{PID: os.Getpid(), Up: up, UpdatedUnix: time.Now().Unix()}
		if stats, err := tun.Stats(); err == nil {
			if !stats.LastHandshake.IsZero() {
				st.LastHandshakeUnix = stats.LastHandshake.Unix()
			}
			if stats.HandshakeRTT > 0 {
				ms := stats.HandshakeRTT.Milliseconds()
				st.HandshakeRTTMs = &ms
			}
			st.RxBytes, st.TxBytes = stats.RxBytes, stats.TxBytes
		}
		st.TCPConns = int64(budget.InUse())
		st.UDPFlows = socks.UDPFlows()
		if err := status.Write(v.StatusPath, st); err != nil {
			logf("%v", err)
		}
	}
	publish(true)
	tick := time.NewTicker(interval)
	defer tick.Stop()
	// Publish sooner while waiting for the first handshake.
	fast := time.NewTicker(250 * time.Millisecond)
	defer fast.Stop()
	handshaken := false
	for {
		select {
		case <-ctx.Done():
			publish(false)
			return nil
		case <-fast.C:
			if handshaken {
				fast.Stop()
				continue
			}
			if st, err := tun.Stats(); err == nil && !st.LastHandshake.IsZero() {
				handshaken = true
				publish(true)
			}
		case <-tick.C:
			publish(true)
		}
	}
}
