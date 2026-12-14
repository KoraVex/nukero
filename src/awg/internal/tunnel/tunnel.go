// Package tunnel assembles an amneziawg-go device on top of the gVisor
// netstack: the whole tunnel lives in this process, with no utun, no root
// and no routes.
package tunnel

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
	"github.com/amnezia-vpn/amneziawg-go/v3/device"
	"github.com/amnezia-vpn/amneziawg-go/v3/tun/netstack"

	"vpnguard.local/awg/internal/config"
	"vpnguard.local/awg/internal/upstream"
)

// Tunnel is a running device with its in-process network stack.
type Tunnel struct {
	dev *device.Device
	net *netstack.Net
	hs  *handshakeTracker

	closeOnce sync.Once
}

// Stats is a snapshot of the peer counters. It never carries keys.
type Stats struct {
	LastHandshake time.Time // zero if no handshake yet
	RxBytes       uint64
	TxBytes       uint64
	// HandshakeRTT is the time between the last handshake initiation sent
	// and the matching response received; zero if not measured yet.
	HandshakeRTT time.Duration
}

// Options for Start.
type Options struct {
	UAPI config.UAPIOptions
	// ErrorLog receives sanitized library errors; nil discards them.
	ErrorLog func(format string, args ...any)
}

// Start creates the netstack interface and the device, applies the
// configuration and brings the device up.
func Start(v *config.Validated, bind conn.Bind, opts Options) (*Tunnel, error) {
	tunDev, tnet, err := netstack.CreateNetTUN(v.Addresses, v.DNS, v.MTU)
	if err != nil {
		return nil, fmt.Errorf("tunnel: netstack: %w", err)
	}
	hs := &handshakeTracker{}
	logger := &device.Logger{
		Verbosef: hs.verbosef,
		Errorf:   sanitizedErrorf(opts.ErrorLog),
	}
	dev := device.NewDevice(tunDev, bind, logger)
	if err := dev.IpcSet(v.UAPI(opts.UAPI)); err != nil {
		dev.Close()
		return nil, fmt.Errorf("tunnel: configuration rejected: %s", ipcReason(err))
	}
	if err := dev.Up(); err != nil {
		dev.Close()
		return nil, fmt.Errorf("tunnel: bring-up failed: %v", err)
	}
	return &Tunnel{dev: dev, net: tnet, hs: hs}, nil
}

// Apply checks a configuration against a real device without any network:
// the device is never brought up and its bind is a no-op.
func Apply(v *config.Validated) error {
	tunDev, _, err := netstack.CreateNetTUN(v.Addresses, v.DNS, v.MTU)
	if err != nil {
		return fmt.Errorf("tunnel: netstack: %w", err)
	}
	dev := device.NewDevice(tunDev, noopBind{}, &device.Logger{Verbosef: device.DiscardLogf, Errorf: device.DiscardLogf})
	defer dev.Close()
	if err := dev.IpcSet(v.UAPI(config.UAPIOptions{})); err != nil {
		return fmt.Errorf("configuration rejected: %s", ipcReason(err))
	}
	return nil
}

// ipcReason strips the IPC wrapper and anything after the first colon of the
// library message that could echo a value; the remaining text names the key.
func ipcReason(err error) string {
	var ipcErr *device.IPCError
	msg := err.Error()
	if errors.As(err, &ipcErr) {
		if inner := errors.Unwrap(ipcErr); inner != nil {
			msg = inner.Error()
		}
	}
	// Library messages look like "failed to parse H1: <detail>" or
	// "failed to parse line \"...\"": keep only the part before a quote.
	if i := strings.IndexAny(msg, "\"`"); i >= 0 {
		msg = strings.TrimSpace(msg[:i])
	}
	return msg
}

// Network returns the tunnel as an upstream.Network.
func (t *Tunnel) Network() upstream.Network { return netAdapter{t.net} }

// Stats reads the peer counters.
func (t *Tunnel) Stats() (Stats, error) {
	var st Stats
	text, err := t.dev.IpcGet()
	if err != nil {
		return st, errors.New("tunnel: stats unavailable")
	}
	var sec, nsec int64
	sc := bufio.NewScanner(strings.NewReader(text))
	for sc.Scan() {
		k, v, ok := strings.Cut(sc.Text(), "=")
		if !ok {
			continue
		}
		switch k {
		case "last_handshake_time_sec":
			sec, _ = strconv.ParseInt(v, 10, 64)
		case "last_handshake_time_nsec":
			nsec, _ = strconv.ParseInt(v, 10, 64)
		case "rx_bytes":
			st.RxBytes, _ = strconv.ParseUint(v, 10, 64)
		case "tx_bytes":
			st.TxBytes, _ = strconv.ParseUint(v, 10, 64)
		}
	}
	if sec != 0 || nsec != 0 {
		st.LastHandshake = time.Unix(sec, nsec)
	}
	st.HandshakeRTT = t.hs.rtt()
	return st, nil
}

// WaitHandshake blocks until the first handshake completes or ctx ends.
func (t *Tunnel) WaitHandshake(ctx context.Context) (time.Time, error) {
	tick := time.NewTicker(10 * time.Millisecond)
	defer tick.Stop()
	for {
		if st, err := t.Stats(); err == nil && !st.LastHandshake.IsZero() {
			return st.LastHandshake, nil
		}
		select {
		case <-ctx.Done():
			return time.Time{}, ctx.Err()
		case <-tick.C:
		}
	}
}

// Rebind reopens the UDP socket on a new ephemeral port (UAPI listen_port=0
// runs the library's BindUpdate). Keys and the session survive; the server
// follows the new source address on the next authenticated packet. Needed on
// macOS after a network switch: the old socket keeps the old network's route.
func (t *Tunnel) Rebind() error {
	if err := t.dev.IpcSet("listen_port=0\n"); err != nil {
		return fmt.Errorf("tunnel: rebind: %s", ipcReason(err))
	}
	return nil
}

// ListenPort is the local UDP port of the bind (0 if unknown).
func (t *Tunnel) ListenPort() uint16 {
	text, err := t.dev.IpcGet()
	if err != nil {
		return 0
	}
	sc := bufio.NewScanner(strings.NewReader(text))
	for sc.Scan() {
		if v, ok := strings.CutPrefix(sc.Text(), "listen_port="); ok {
			p, _ := strconv.ParseUint(v, 10, 16)
			return uint16(p)
		}
	}
	return 0
}

// UnansweredHandshakeSince is when the first handshake initiation still
// waiting for a response was sent; zero when none is outstanding.
func (t *Tunnel) UnansweredHandshakeSince() time.Time {
	if ns := t.hs.unansweredSince.Load(); ns != 0 {
		return time.Unix(0, ns)
	}
	return time.Time{}
}

// Close tears the device down (its tun and bind included).
func (t *Tunnel) Close() {
	t.closeOnce.Do(func() { t.dev.Close() })
}

type netAdapter struct{ n *netstack.Net }

func (a netAdapter) DialTCP(ctx context.Context, addr netip.AddrPort) (net.Conn, error) {
	return a.n.DialContextTCPAddrPort(ctx, addr)
}

func (a netAdapter) DialUDP(addr netip.AddrPort) (net.Conn, error) {
	return a.n.DialUDPAddrPort(netip.AddrPort{}, addr)
}

func (a netAdapter) LookupHost(ctx context.Context, host string) ([]string, error) {
	return a.n.LookupContextHost(ctx, host)
}

// handshakeTracker measures handshake round trips from the library's own
// verbose events, matched by their constant format strings; the formatted
// text is never produced or stored.
type handshakeTracker struct {
	sentAt atomic.Int64 // unix nanos of the last initiation sent
	rttNs  atomic.Int64
	// unansweredSince is the unix nanos of the first initiation sent since
	// the last response (0: none outstanding). Retries keep the first time.
	unansweredSince atomic.Int64
}

const (
	fmtSendInitiation  = "%v - Sending handshake initiation"
	fmtReceiveResponse = "%v - Received handshake response"
)

func (h *handshakeTracker) verbosef(format string, _ ...any) {
	switch format {
	case fmtSendInitiation:
		now := time.Now().UnixNano()
		h.sentAt.Store(now)
		h.unansweredSince.CompareAndSwap(0, now)
	case fmtReceiveResponse:
		h.unansweredSince.Store(0)
		if sent := h.sentAt.Swap(0); sent != 0 {
			h.rttNs.Store(time.Now().UnixNano() - sent)
		}
	}
}

func (h *handshakeTracker) rtt() time.Duration { return time.Duration(h.rttNs.Load()) }

// sanitizedErrorf forwards library errors with peer identities replaced and
// identical messages rate-limited to one per 30 s.
func sanitizedErrorf(sink func(string, ...any)) func(string, ...any) {
	if sink == nil {
		return device.DiscardLogf
	}
	var mu sync.Mutex
	last := map[string]time.Time{}
	return func(format string, args ...any) {
		mu.Lock()
		now := time.Now()
		if t, ok := last[format]; ok && now.Sub(t) < 30*time.Second {
			mu.Unlock()
			return
		}
		last[format] = now
		mu.Unlock()
		clean := make([]any, len(args))
		for i, a := range args {
			switch a.(type) {
			case *device.Peer:
				clean[i] = "peer"
			default:
				clean[i] = a
			}
		}
		sink("awg: "+format, clean...)
	}
}

// noopBind is a Bind that never touches the network (used by check).
type noopBind struct{}

func (noopBind) Open(uint16) ([]conn.ReceiveFunc, uint16, error) { return nil, 0, nil }
func (noopBind) Close() error                                    { return nil }
func (noopBind) SetMark(uint32) error                            { return nil }
func (noopBind) Send([][]byte, conn.Endpoint) error              { return nil }
func (noopBind) ParseEndpoint(s string) (conn.Endpoint, error) {
	ap, err := netip.ParseAddrPort(s)
	if err != nil {
		return nil, err
	}
	return &conn.StdNetEndpoint{AddrPort: ap}, nil
}
func (noopBind) BatchSize() int { return 1 }
