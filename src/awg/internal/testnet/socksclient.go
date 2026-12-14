package testnet

import (
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/netip"
	"time"
)

// SocksRequest performs greeting + request with an explicit address encoding
// and returns the reply code and bound address.
func SocksRequest(c net.Conn, cmd byte, atyp byte, addr []byte, port uint16) (byte, netip.AddrPort, error) {
	_ = c.SetDeadline(time.Now().Add(15 * time.Second))
	defer c.SetDeadline(time.Time{})
	if _, err := c.Write([]byte{5, 1, 0}); err != nil {
		return 0, netip.AddrPort{}, err
	}
	var g [2]byte
	if _, err := io.ReadFull(c, g[:]); err != nil {
		return 0, netip.AddrPort{}, err
	}
	if g[0] != 5 || g[1] != 0 {
		return 0, netip.AddrPort{}, errors.New("method rejected")
	}
	req := []byte{5, cmd, 0, atyp}
	if atyp == 3 {
		req = append(req, byte(len(addr)))
	}
	req = append(req, addr...)
	req = binary.BigEndian.AppendUint16(req, port)
	if _, err := c.Write(req); err != nil {
		return 0, netip.AddrPort{}, err
	}
	var rep [10]byte
	if _, err := io.ReadFull(c, rep[:]); err != nil {
		return 0, netip.AddrPort{}, err
	}
	bound := netip.AddrPortFrom(netip.AddrFrom4([4]byte(rep[4:8])), binary.BigEndian.Uint16(rep[8:10]))
	return rep[1], bound, nil
}

// SocksConnect opens a CONNECT tunnel to host:port (IPv4 literal or name).
func SocksConnect(proxy string, host string, port uint16) (net.Conn, byte, error) {
	c, err := net.Dial("tcp4", proxy)
	if err != nil {
		return nil, 0, err
	}
	var rep byte
	if ip, perr := netip.ParseAddr(host); perr == nil && ip.Is4() {
		a := ip.As4()
		rep, _, err = SocksRequest(c, 1, 1, a[:], port)
	} else {
		rep, _, err = SocksRequest(c, 1, 3, []byte(host), port)
	}
	if err != nil || rep != 0 {
		c.Close()
		return nil, rep, err
	}
	return c, 0, nil
}

// UDPAssociation is a client-side UDP ASSOCIATE session.
type UDPAssociation struct {
	Ctrl  net.Conn
	Relay netip.AddrPort
	UDP   *net.UDPConn
}

// SocksAssociate opens a UDP association and a client UDP socket.
func SocksAssociate(proxy string) (*UDPAssociation, error) {
	c, err := net.Dial("tcp4", proxy)
	if err != nil {
		return nil, err
	}
	rep, bound, err := SocksRequest(c, 3, 1, []byte{0, 0, 0, 0}, 0)
	if err != nil || rep != 0 {
		c.Close()
		if err == nil {
			err = errors.New("associate refused")
		}
		return nil, err
	}
	u, err := net.DialUDP("udp4", nil, net.UDPAddrFromAddrPort(bound))
	if err != nil {
		c.Close()
		return nil, err
	}
	return &UDPAssociation{Ctrl: c, Relay: bound, UDP: u}, nil
}

// Close ends the association.
func (a *UDPAssociation) Close() {
	a.UDP.Close()
	a.Ctrl.Close()
}

// UDPHeader encodes a SOCKS5 UDP request header (frag is normally 0).
func UDPHeader(frag byte, host string, port uint16) []byte {
	h := []byte{0, 0, frag}
	if ip, err := netip.ParseAddr(host); err == nil {
		if ip.Is4() {
			a := ip.As4()
			h = append(h, 1)
			h = append(h, a[:]...)
		} else {
			a := ip.As16()
			h = append(h, 4)
			h = append(h, a[:]...)
		}
	} else {
		h = append(h, 3, byte(len(host)))
		h = append(h, host...)
	}
	return binary.BigEndian.AppendUint16(h, port)
}

// Exchange sends one datagram and waits for one reply payload.
func (a *UDPAssociation) Exchange(host string, port uint16, payload []byte, timeout time.Duration) ([]byte, error) {
	pkt := append(UDPHeader(0, host, port), payload...)
	if _, err := a.UDP.Write(pkt); err != nil {
		return nil, err
	}
	_ = a.UDP.SetReadDeadline(time.Now().Add(timeout))
	buf := make([]byte, 65535)
	n, err := a.UDP.Read(buf)
	if err != nil {
		return nil, err
	}
	if n < 10 || buf[3] != 1 {
		return nil, errors.New("bad reply header")
	}
	return append([]byte(nil), buf[10:n]...), nil
}
