// Package bind provides a UDP bind pinned to one physical interface with
// IP_BOUND_IF, so a probe reaches the server directly even while utun99
// holds the default route.
package bind

import (
	"errors"
	"fmt"
	"net"
	"syscall"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
)

// ipBoundIf is IP_BOUND_IF from <netinet/in.h> (darwin).
const ipBoundIf = 25

// BoundBind wraps the standard bind and pins its IPv4 socket to an interface.
type BoundBind struct {
	*conn.StdNetBind
	ifIndex int
}

// NewBound returns a bind pinned to the named interface.
func NewBound(ifName string) (*BoundBind, error) {
	ifi, err := net.InterfaceByName(ifName)
	if err != nil {
		return nil, fmt.Errorf("bind: unknown interface %q", ifName)
	}
	std, ok := conn.NewStdNetBind().(*conn.StdNetBind)
	if !ok {
		return nil, errors.New("bind: unexpected default bind type")
	}
	return &BoundBind{StdNetBind: std, ifIndex: ifi.Index}, nil
}

// Open opens the sockets and pins the IPv4 one before any packet is sent.
func (b *BoundBind) Open(port uint16) ([]conn.ReceiveFunc, uint16, error) {
	fns, actual, err := b.StdNetBind.Open(port)
	if err != nil {
		return nil, 0, err
	}
	fd, err := b.StdNetBind.PeekLookAtSocketFd4()
	if err != nil {
		_ = b.StdNetBind.Close()
		return nil, 0, fmt.Errorf("bind: no IPv4 socket: %w", err)
	}
	if err := syscall.SetsockoptInt(fd, syscall.IPPROTO_IP, ipBoundIf, b.ifIndex); err != nil {
		_ = b.StdNetBind.Close()
		return nil, 0, fmt.Errorf("bind: IP_BOUND_IF: %w", err)
	}
	return fns, actual, nil
}
