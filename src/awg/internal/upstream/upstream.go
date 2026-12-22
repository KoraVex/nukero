// Package upstream is the narrow seam between the local proxy front-ends
// (SOCKS5, HTTP) and the tunnel: dialing and name resolution happen inside
// the tunnel, IPv4 only.
package upstream

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Network is what the tunnel provides. *netstack.Net is adapted to it by the
// tunnel package; tests use a loopback implementation.
type Network interface {
	DialTCP(ctx context.Context, addr netip.AddrPort) (net.Conn, error)
	DialUDP(addr netip.AddrPort) (net.Conn, error)
	LookupHost(ctx context.Context, host string) ([]string, error)
}

// Errors classified for protocol replies.
var (
	ErrAddressType     = errors.New("address type not supported")
	ErrHostUnreachable = errors.New("host unreachable")
	ErrRefused         = errors.New("connection refused")
	ErrTimeout         = errors.New("timed out")
	ErrBadAddress      = errors.New("invalid address")
)

// DialTimeout bounds one outbound connection attempt (resolution included).
const DialTimeout = 10 * time.Second

// Dialer resolves and dials through a Network.
type Dialer struct {
	Net     Network
	Timeout time.Duration
}

func (d *Dialer) timeout() time.Duration {
	if d.Timeout > 0 {
		return d.Timeout
	}
	return DialTimeout
}

// ResolveIPv4 returns an IPv4 address for host: a literal is used as is, an
// IPv6 literal yields ErrAddressType, a name is resolved inside the tunnel.
func (d *Dialer) ResolveIPv4(ctx context.Context, host string) (netip.Addr, error) {
	host = strings.TrimSuffix(strings.TrimPrefix(host, "["), "]")
	if host == "" || len(host) > 253 {
		return netip.Addr{}, ErrBadAddress
	}
	if a, err := netip.ParseAddr(host); err == nil {
		a = a.Unmap()
		if !a.Is4() {
			return netip.Addr{}, ErrAddressType
		}
		return a, nil
	}
	addrs, err := d.Net.LookupHost(ctx, host)
	if err != nil {
		if ctx.Err() != nil {
			return netip.Addr{}, ErrTimeout
		}
		return netip.Addr{}, ErrHostUnreachable
	}
	for _, s := range addrs {
		if a, err := netip.ParseAddr(s); err == nil && a.Unmap().Is4() {
			return a.Unmap(), nil
		}
	}
	return netip.Addr{}, ErrAddressType
}

// DialTCPAddr connects directly to an IPv4 AddrPort inside the tunnel without
// string formatting or re-parsing.
func (d *Dialer) DialTCPAddr(ctx context.Context, addr netip.AddrPort) (net.Conn, error) {
	ip := addr.Addr().Unmap()
	if !ip.Is4() {
		return nil, ErrAddressType
	}
	if addr.Port() == 0 {
		return nil, ErrBadAddress
	}
	ctx, cancel := context.WithTimeout(ctx, d.timeout())
	defer cancel()
	c, err := d.Net.DialTCP(ctx, netip.AddrPortFrom(ip, addr.Port()))
	if err != nil {
		return nil, classify(ctx, err)
	}
	return c, nil
}

// DialTCP connects to host:port inside the tunnel.
func (d *Dialer) DialTCP(ctx context.Context, host string, port uint16) (net.Conn, error) {
	if port == 0 {
		return nil, ErrBadAddress
	}
	ctx, cancel := context.WithTimeout(ctx, d.timeout())
	defer cancel()
	ip, err := d.ResolveIPv4(ctx, host)
	if err != nil {
		return nil, err
	}
	c, err := d.Net.DialTCP(ctx, netip.AddrPortFrom(ip, port))
	if err != nil {
		return nil, classify(ctx, err)
	}
	return c, nil
}

// DialContext adapts DialTCP to net/http.Transport.
func (d *Dialer) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	if network != "tcp" && network != "tcp4" {
		return nil, ErrAddressType
	}
	host, portStr, err := net.SplitHostPort(address)
	if err != nil {
		return nil, ErrBadAddress
	}
	port, err := strconv.ParseUint(portStr, 10, 16)
	if err != nil {
		return nil, ErrBadAddress
	}
	return d.DialTCP(ctx, host, uint16(port))
}

func classify(ctx context.Context, err error) error {
	if ctx.Err() != nil {
		return ErrTimeout
	}
	msg := strings.ToLower(err.Error())
	switch {
	case strings.Contains(msg, "refused"):
		return ErrRefused
	case strings.Contains(msg, "timed out") || strings.Contains(msg, "timeout"):
		return ErrTimeout
	default:
		return ErrHostUnreachable
	}
}

// Limiter caps concurrent work items (connections, flows) using a lock-free atomic counter.
type Limiter struct {
	max   int64
	inUse atomic.Int64
}

// NewLimiter returns a Limiter with n slots.
func NewLimiter(n int) *Limiter { return &Limiter{max: int64(n)} }

// TryAcquire takes a slot without blocking.
func (l *Limiter) TryAcquire() bool {
	for {
		cur := l.inUse.Load()
		if cur >= l.max {
			return false
		}
		if l.inUse.CompareAndSwap(cur, cur+1) {
			return true
		}
	}
}

// Release frees a slot taken by TryAcquire.
func (l *Limiter) Release() { l.inUse.Add(-1) }

// InUse reports the number of taken slots.
func (l *Limiter) InUse() int { return int(l.inUse.Load()) }

// copyBufferSize is the size of pooled relay buffers.
const copyBufferSize = 64 * 1024

var bufPool = sync.Pool{New: func() any { b := make([]byte, copyBufferSize); return &b }}

type closeWriter interface{ CloseWrite() error }

// Relay copies both directions between a and b until both are done, then
// closes both. Half-close is propagated when supported. Runs one direction on
// the caller goroutine and one on a helper goroutine (halving goroutine churn).
func Relay(a, b net.Conn) {
	pipe := func(dst, src net.Conn) {
		bp := bufPool.Get().(*[]byte)
		_, err := copyWithBuffer(dst, src, *bp)
		bufPool.Put(bp)
		if cw, ok := dst.(closeWriter); ok && err == nil {
			_ = cw.CloseWrite()
		} else {
			// Unblock the opposite direction.
			_ = dst.Close()
			_ = src.Close()
		}
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		pipe(a, b)
	}()
	pipe(b, a)
	<-done
	_ = a.Close()
	_ = b.Close()
}

func copyWithBuffer(dst net.Conn, src net.Conn, buf []byte) (int64, error) {
	var written int64
	for {
		n, rerr := src.Read(buf)
		if n > 0 {
			w, werr := dst.Write(buf[:n])
			written += int64(w)
			if werr != nil {
				return written, werr
			}
			if w != n {
				return written, errors.New("short write")
			}
		}
		if rerr != nil {
			if errors.Is(rerr, io.EOF) {
				return written, nil
			}
			return written, rerr
		}
	}
}
