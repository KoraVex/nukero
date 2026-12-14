// Package testnet provides an upstream.Network backed by the host loopback,
// for protocol tests of the proxy front-ends without a tunnel.
package testnet

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"sync"
)

// Loopback dials real loopback sockets. Names resolve through Hosts; every
// address in Hosts must be a loopback address the test listens on.
type Loopback struct {
	mu    sync.Mutex
	Hosts map[string][]string
}

// DialTCP dials addr on the host stack.
func (l *Loopback) DialTCP(ctx context.Context, addr netip.AddrPort) (net.Conn, error) {
	var d net.Dialer
	return d.DialContext(ctx, "tcp4", addr.String())
}

// DialUDP opens a connected UDP socket to addr.
func (l *Loopback) DialUDP(addr netip.AddrPort) (net.Conn, error) {
	return net.DialUDP("udp4", nil, net.UDPAddrFromAddrPort(addr))
}

// LookupHost resolves from the static table.
func (l *Loopback) LookupHost(ctx context.Context, host string) ([]string, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if a, ok := l.Hosts[host]; ok {
		return a, nil
	}
	return nil, errors.New("no such host")
}

// TCPEcho starts a TCP echo server on 127.0.0.1 and returns its address.
func TCPEcho() (netip.AddrPort, func(), error) {
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return netip.AddrPort{}, nil, err
	}
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				buf := make([]byte, 32*1024)
				for {
					n, err := c.Read(buf)
					if n > 0 {
						if _, werr := c.Write(buf[:n]); werr != nil {
							return
						}
					}
					if err != nil {
						return
					}
				}
			}()
		}
	}()
	return ln.Addr().(*net.TCPAddr).AddrPort(), func() { ln.Close() }, nil
}

// UDPEcho starts a UDP echo server on 127.0.0.1 and returns its address.
func UDPEcho() (netip.AddrPort, func(), error) {
	pc, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		return netip.AddrPort{}, nil, err
	}
	go func() {
		buf := make([]byte, 65535)
		for {
			n, src, err := pc.ReadFromUDPAddrPort(buf)
			if err != nil {
				return
			}
			_, _ = pc.WriteToUDPAddrPort(buf[:n], src)
		}
	}()
	return pc.LocalAddr().(*net.UDPAddr).AddrPort(), func() { pc.Close() }, nil
}
