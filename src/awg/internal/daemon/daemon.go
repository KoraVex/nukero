// Package daemon wires the tunnel and the proxy front-ends together: it is
// the body of `nukero-awg run`, kept importable for end-to-end tests.
package daemon

import (
	"context"
	"fmt"
	"net"
	"os"
	"time"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"

	"nukero.local/awg/internal/bind"
	"nukero.local/awg/internal/config"
	"nukero.local/awg/internal/httpproxy"
	"nukero.local/awg/internal/roam"
	"nukero.local/awg/internal/socks5"
	"nukero.local/awg/internal/status"
	"nukero.local/awg/internal/tunnel"
	"nukero.local/awg/internal/upstream"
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
	udpBind := opts.Bind
	if udpBind == nil {
		udpBind = bind.NewDefault()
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
	_ = udpConn.SetReadBuffer(4 * 1024 * 1024)
	_ = udpConn.SetWriteBuffer(4 * 1024 * 1024)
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
	nbind := roam.NewNotifyingBind(udpBind)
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

	var lastPublished status.Status
	var lastPublishedAt time.Time
	var lastIpcAt time.Time
	hasPublished := false
	wasBusy := false
	dedupWindow := 30 * time.Second
	idleIpcInterval := 15 * time.Second
	if interval < time.Second {
		dedupWindow = 0
		idleIpcInterval = 0
	}

	publish := func(up, force bool) {
		now := time.Now()
		tcpConns := int64(budget.InUse())
		udpFlows := socks.UDPFlows()
		isBusy := tcpConns > 0 || udpFlows > 0
		transitionToIdle := wasBusy && !isBusy
		wasBusy = isBusy

		// While completely idle (0 TCP/UDP) and production interval >= 1s, skip redundant
		// IpcGet() calls between 15 s boundaries unless forced or transitioning active -> idle.
		if !force && !isBusy && !transitionToIdle && hasPublished &&
			idleIpcInterval > 0 && now.Sub(lastIpcAt) < idleIpcInterval {
			return
		}

		st := status.Status{PID: os.Getpid(), Up: up, UpdatedUnix: now.Unix()}
		if stats, err := tun.Stats(); err == nil {
			lastIpcAt = now
			if !stats.LastHandshake.IsZero() {
				st.LastHandshakeUnix = stats.LastHandshake.Unix()
			}
			if stats.HandshakeRTT > 0 {
				ms := stats.HandshakeRTT.Milliseconds()
				st.HandshakeRTTMs = &ms
			}
			st.RxBytes, st.TxBytes = stats.RxBytes, stats.TxBytes
		}
		st.TCPConns = tcpConns
		st.UDPFlows = udpFlows

		if !force && !transitionToIdle && hasPublished && dedupWindow > 0 && now.Sub(lastPublishedAt) < dedupWindow &&
			st.Up == lastPublished.Up &&
			st.LastHandshakeUnix == lastPublished.LastHandshakeUnix &&
			st.RxBytes == lastPublished.RxBytes &&
			st.TxBytes == lastPublished.TxBytes &&
			st.TCPConns == lastPublished.TCPConns &&
			st.UDPFlows == lastPublished.UDPFlows {
			return
		}
		if err := status.Write(v.StatusPath, st); err != nil {
			logf("%v", err)
			return
		}
		lastPublished = st
		lastPublishedAt = now
		hasPublished = true
	}
	publish(true, true)
	if opts.Ready != nil {
		close(opts.Ready)
	}
	tick := time.NewTicker(interval)
	defer tick.Stop()
	// Event-driven first handshake publication (zero 250 ms polling).
	firstHS := tun.FirstHandshake()
	for {
		select {
		case <-ctx.Done():
			publish(false, true)
			return nil
		case <-firstHS:
			firstHS = nil
			// amneziawg-go logs "Received handshake response" just before storing lastHandshakeNano.
			deadline := time.Now().Add(100 * time.Millisecond)
			for time.Now().Before(deadline) {
				if st, err := tun.Stats(); err == nil && !st.LastHandshake.IsZero() {
					break
				}
				select {
				case <-ctx.Done():
					publish(false, true)
					return nil
				case <-time.After(2 * time.Millisecond):
				}
			}
			publish(true, true)
		case <-tick.C:
			publish(true, false)
		}
	}
}
