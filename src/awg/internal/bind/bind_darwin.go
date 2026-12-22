// Package bind provides a zero-alloc IPv4-only Darwin UDP conn.Bind for both
// the main daemon and interface-pinned probes (IP_BOUND_IF), eliminating the
// unused udp6 socket and per-packet heap allocations of StdNetBind on macOS.
package bind

import (
	"errors"
	"fmt"
	"net"
	"net/netip"
	"sync"
	"syscall"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
)

// ipBoundIf is IP_BOUND_IF from <netinet/in.h> (darwin).
const ipBoundIf = 25

// UDPBind is a zero-alloc IPv4-only Darwin conn.Bind. When ifIndex > 0, the
// socket is pinned to that interface with IP_BOUND_IF before any packet is sent.
type UDPBind struct {
	mu      sync.Mutex
	udpConn *net.UDPConn
	ifIndex int
}

// BoundBind is an alias kept for callers that reference the pinned bind type.
type BoundBind = UDPBind

// NewDefault returns a zero-alloc IPv4-only Darwin UDP bind.
func NewDefault() *UDPBind {
	return &UDPBind{}
}

// NewBound returns a zero-alloc IPv4-only bind pinned to the named interface.
func NewBound(ifName string) (*UDPBind, error) {
	ifi, err := net.InterfaceByName(ifName)
	if err != nil {
		return nil, fmt.Errorf("bind: unknown interface %q", ifName)
	}
	return &UDPBind{ifIndex: ifi.Index}, nil
}

// udpEndpoint is an immutable conn.Endpoint cached by lastAddr in receiveFunc
// so steady-state packets from the single WireGuard peer allocate 0 bytes/op
// without racing with RoutineSequentialSender.
type udpEndpoint struct {
	dst netip.AddrPort
}

var _ conn.Endpoint = (*udpEndpoint)(nil)

func (e *udpEndpoint) ClearSrc()           {}
func (e *udpEndpoint) SrcToString() string { return "" }
func (e *udpEndpoint) DstToString() string { return e.dst.String() }
func (e *udpEndpoint) DstToBytes() []byte {
	b, _ := e.dst.MarshalBinary()
	return b
}
func (e *udpEndpoint) DstIP() netip.Addr { return e.dst.Addr() }
func (e *udpEndpoint) SrcIP() netip.Addr { return netip.Addr{} }

func (b *UDPBind) Open(port uint16) ([]conn.ReceiveFunc, uint16, error) {
	b.mu.Lock()
	defer b.mu.Unlock()

	if b.udpConn != nil {
		return nil, 0, conn.ErrBindAlreadyOpen
	}

	c, err := net.ListenUDP("udp4", &net.UDPAddr{Port: int(port)})
	if err != nil {
		return nil, 0, err
	}

	// Best-effort socket buffer sizing: step down 7 -> 4 -> 2 MiB on ENOBUFS, never failing Open.
	for _, sz := range []int{7 << 20, 4 << 20, 2 << 20} {
		if c.SetReadBuffer(sz) == nil {
			break
		}
	}
	for _, sz := range []int{7 << 20, 4 << 20, 2 << 20} {
		if c.SetWriteBuffer(sz) == nil {
			break
		}
	}

	if b.ifIndex > 0 {
		rawConn, err := c.SyscallConn()
		if err != nil {
			_ = c.Close()
			return nil, 0, fmt.Errorf("bind: syscall conn: %w", err)
		}
		var sockErr error
		if ctrlErr := rawConn.Control(func(fd uintptr) {
			sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, ipBoundIf, b.ifIndex)
		}); ctrlErr != nil {
			_ = c.Close()
			return nil, 0, fmt.Errorf("bind: control: %w", ctrlErr)
		}
		if sockErr != nil {
			_ = c.Close()
			return nil, 0, fmt.Errorf("bind: IP_BOUND_IF: %w", sockErr)
		}
	}

	b.udpConn = c
	actualPort := uint16(c.LocalAddr().(*net.UDPAddr).Port)

	var lastAddr netip.AddrPort
	var lastEP *udpEndpoint

	recvFn := func(packets [][]byte, sizes []int, eps []conn.Endpoint) (int, error) {
		n, addr, err := c.ReadFromUDPAddrPort(packets[0])
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return 0, net.ErrClosed
			}
			return 0, err
		}
		addr = netip.AddrPortFrom(addr.Addr().Unmap(), addr.Port())
		if addr != lastAddr || lastEP == nil {
			lastAddr = addr
			lastEP = &udpEndpoint{dst: addr}
		}
		sizes[0] = n
		eps[0] = lastEP
		return 1, nil
	}

	return []conn.ReceiveFunc{recvFn}, actualPort, nil
}

func (b *UDPBind) Close() error {
	b.mu.Lock()
	c := b.udpConn
	b.udpConn = nil
	b.mu.Unlock()
	if c != nil {
		return c.Close()
	}
	return nil
}

func (b *UDPBind) SetMark(mark uint32) error { return nil }

func (b *UDPBind) BatchSize() int { return 1 }

func (b *UDPBind) ParseEndpoint(s string) (conn.Endpoint, error) {
	ap, err := netip.ParseAddrPort(s)
	if err != nil {
		return nil, err
	}
	ap = netip.AddrPortFrom(ap.Addr().Unmap(), ap.Port())
	if !ap.Addr().Is4() {
		return nil, errors.New("bind: IPv4 endpoints only")
	}
	return &udpEndpoint{dst: ap}, nil
}

func (b *UDPBind) Send(bufs [][]byte, endpoint conn.Endpoint) error {
	ep, ok := endpoint.(*udpEndpoint)
	if !ok {
		return conn.ErrWrongEndpointType
	}
	b.mu.Lock()
	c := b.udpConn
	b.mu.Unlock()
	if c == nil {
		return net.ErrClosed
	}
	for _, buf := range bufs {
		if _, err := c.WriteToUDPAddrPort(buf, ep.dst); err != nil {
			return err
		}
	}
	return nil
}
