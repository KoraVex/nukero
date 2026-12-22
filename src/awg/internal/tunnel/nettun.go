package tunnel

import (
	"context"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/amnezia-vpn/amneziawg-go/v3/tun"
	"golang.org/x/net/dns/dnsmessage"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/icmp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
)

const (
	netTunNICID     tcpip.NICID = 1
	netTunQueueSize             = 1024
	netTunBatchSize             = 4 // Bound per-worker buffers while still draining bursts.
)

// netTun is a lean IPv4-only userspace tun.Device + upstream.Network built
// directly on gVisor's channel.Endpoint without intermediate packet channels.
type netTun struct {
	ep         *channel.Endpoint
	stack      *stack.Stack
	events     chan tun.Event
	notifyCh   chan struct{}
	notifyHdl  *channel.NotificationHandle
	closed     chan struct{}
	closeOnce  sync.Once
	mtu        int
	dnsServers []netip.Addr
}

func createNetTUN(localAddresses, dnsServers []netip.Addr, mtu int) (*netTun, error) {
	if mtu <= 0 {
		mtu = 1280
	}
	opts := stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol, icmp.NewProtocol4},
		HandleLocal:        true,
	}
	st := stack.New(opts)

	// Keep upstream TCP buffer and congestion defaults. Large receive windows
	// increase per-connection memory without a consistent throughput benefit.
	sackEnabled := tcpip.TCPSACKEnabled(true)
	if err := st.SetTransportProtocolOption(tcp.ProtocolNumber, &sackEnabled); err != nil {
		st.Close()
		return nil, fmt.Errorf("enable TCP SACK: %v", err)
	}

	ep := channel.New(netTunQueueSize, uint32(mtu), "")
	if tcpipErr := st.CreateNIC(netTunNICID, ep); tcpipErr != nil {
		ep.Close()
		st.Close()
		return nil, fmt.Errorf("create NIC: %v", tcpipErr)
	}

	var hasV4 bool
	for _, ip := range localAddresses {
		ip = ip.Unmap()
		if !ip.Is4() {
			continue
		}
		hasV4 = true
		protoAddr := tcpip.ProtocolAddress{
			Protocol:          ipv4.ProtocolNumber,
			AddressWithPrefix: tcpip.AddrFrom4(ip.As4()).WithPrefix(),
		}
		if tcpipErr := st.AddProtocolAddress(netTunNICID, protoAddr, stack.AddressProperties{}); tcpipErr != nil {
			ep.Close()
			st.Close()
			return nil, fmt.Errorf("add address %v: %v", ip, tcpipErr)
		}
	}
	if !hasV4 {
		ep.Close()
		st.Close()
		return nil, errors.New("no IPv4 tunnel address configured")
	}

	st.SetRouteTable([]tcpip.Route{
		{
			Destination: header.IPv4EmptySubnet,
			NIC:         netTunNICID,
		},
	})

	var dnsV4 []netip.Addr
	for _, d := range dnsServers {
		d = d.Unmap()
		if d.Is4() {
			dnsV4 = append(dnsV4, d)
		}
	}

	nt := &netTun{
		ep:         ep,
		stack:      st,
		events:     make(chan tun.Event, 5),
		notifyCh:   make(chan struct{}, 1),
		closed:     make(chan struct{}),
		mtu:        mtu,
		dnsServers: dnsV4,
	}
	nt.notifyHdl = ep.AddNotify(nt)
	nt.events <- tun.EventUp
	return nt, nil
}

// WriteNotify implements channel.Notification without blocking (never deadlocks with Close).
func (t *netTun) WriteNotify() {
	select {
	case t.notifyCh <- struct{}{}:
	default:
	}
}

func (t *netTun) File() *os.File           { return nil }
func (t *netTun) MTU() (int, error)        { return t.mtu, nil }
func (t *netTun) Name() (string, error)    { return "nukero-awg", nil }
func (t *netTun) Events() <-chan tun.Event { return t.events }
func (t *netTun) BatchSize() int           { return netTunBatchSize }

func (t *netTun) Close() error {
	t.closeOnce.Do(func() {
		close(t.closed)
		t.ep.RemoveNotify(t.notifyHdl)
		t.stack.RemoveNIC(netTunNICID)
		t.ep.Close()
		t.stack.Close()
		close(t.events)
	})
	return nil
}

// Read drains up to len(bufs) outbound IPv4 packets directly from channel.Endpoint
// without intermediate channels or pkt.ToView() allocations.
func (t *netTun) Read(bufs [][]byte, sizes []int, offset int) (int, error) {
	if len(bufs) == 0 {
		return 0, nil
	}
	maxPkts := len(bufs)
	if len(sizes) < maxPkts {
		maxPkts = len(sizes)
	}

	// Wait for the first packet.
	var pkt stack.PacketBufferPtr
	for {
		pkt = t.ep.Read()
		if !pkt.IsNil() {
			break
		}
		select {
		case <-t.closed:
			return 0, os.ErrClosed
		case <-t.notifyCh:
		}
	}

	n := 0
	for {
		dst := bufs[n][offset:]
		copied := 0
		for _, s := range pkt.AsSlices() {
			copied += copy(dst[copied:], s)
			if copied >= len(dst) {
				break
			}
		}
		pkt.DecRef()
		sizes[n] = copied
		n++
		if n >= maxPkts {
			break
		}
		pkt = t.ep.Read()
		if pkt.IsNil() {
			break
		}
	}
	return n, nil
}

// Write injects inbound IPv4 packets into gVisor and releases each PacketBuffer ref.
func (t *netTun) Write(bufs [][]byte, offset int) (int, error) {
	written := 0
	for _, buf := range bufs {
		if len(buf) <= offset {
			continue
		}
		packet := buf[offset:]
		if len(packet) == 0 {
			continue
		}
		if packet[0]>>4 != 4 {
			written++
			continue
		}
		pkb := stack.NewPacketBuffer(stack.PacketBufferOptions{
			Payload: buffer.MakeWithData(packet),
		})
		t.ep.InjectInbound(ipv4.ProtocolNumber, pkb)
		pkb.DecRef()
		written++
	}
	return written, nil
}

// DialTCP implements upstream.Network.
func (t *netTun) DialTCP(ctx context.Context, addr netip.AddrPort) (net.Conn, error) {
	ip := addr.Addr().Unmap()
	if !ip.Is4() {
		return nil, errors.New("IPv4 only")
	}
	fa := tcpip.FullAddress{
		NIC:  netTunNICID,
		Addr: tcpip.AddrFrom4(ip.As4()),
		Port: addr.Port(),
	}
	return gonet.DialContextTCP(ctx, t.stack, fa, ipv4.ProtocolNumber)
}

// DialUDP implements upstream.Network.
func (t *netTun) DialUDP(addr netip.AddrPort) (net.Conn, error) {
	ip := addr.Addr().Unmap()
	if !ip.Is4() {
		return nil, errors.New("IPv4 only")
	}
	fa := tcpip.FullAddress{
		NIC:  netTunNICID,
		Addr: tcpip.AddrFrom4(ip.As4()),
		Port: addr.Port(),
	}
	return gonet.DialUDP(t.stack, nil, &fa, ipv4.ProtocolNumber)
}

// LookupHost implements upstream.Network with IPv4 TypeA DNS queries inside the tunnel.
func (t *netTun) LookupHost(ctx context.Context, host string) ([]string, error) {
	if ip, err := netip.ParseAddr(host); err == nil {
		ip = ip.Unmap()
		if !ip.Is4() {
			return nil, errors.New("IPv4 only")
		}
		return []string{ip.String()}, nil
	}
	if len(t.dnsServers) == 0 {
		return nil, errors.New("no DNS servers configured")
	}

	fqdn := host
	if len(fqdn) == 0 || fqdn[len(fqdn)-1] != '.' {
		fqdn += "."
	}
	name, err := dnsmessage.NewName(fqdn)
	if err != nil {
		return nil, err
	}

	var idBuf [2]byte
	if _, err := rand.Read(idBuf[:]); err != nil {
		return nil, err
	}
	txID := binary.BigEndian.Uint16(idBuf[:])

	msg := dnsmessage.Message{
		Header: dnsmessage.Header{ID: txID, RecursionDesired: true},
		Questions: []dnsmessage.Question{
			{Name: name, Type: dnsmessage.TypeA, Class: dnsmessage.ClassINET},
		},
	}
	wire, err := msg.Pack()
	if err != nil {
		return nil, err
	}

	var lastErr error
	for i, server := range t.dnsServers {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		// Reserve time for each remaining resolver, including TCP fallback.
		budget := 3 * time.Second
		if deadline, ok := ctx.Deadline(); ok {
			budget = min(5*time.Second, time.Until(deadline)/time.Duration(len(t.dnsServers)-i))
		}
		attempt, cancel := context.WithTimeout(ctx, budget)
		ips, qerr := t.queryDNSServer(attempt, server, txID, name, wire, false)
		cancel()
		if qerr == nil && len(ips) > 0 {
			return ips, nil
		}
		lastErr = qerr
	}
	if lastErr != nil {
		return nil, lastErr
	}
	return nil, errors.New("no IPv4 DNS answer")
}

func (t *netTun) queryDNSServer(ctx context.Context, server netip.Addr, txID uint16, name dnsmessage.Name, query []byte, tcp bool) ([]string, error) {
	addr := netip.AddrPortFrom(server, 53)
	var conn net.Conn
	var err error
	if tcp {
		conn, err = t.DialTCP(ctx, addr)
	} else {
		conn, err = t.DialUDP(addr)
	}
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	// Interrupt a blocked read on cancellation without closing a gVisor endpoint twice.
	stop := context.AfterFunc(ctx, func() { _ = conn.SetDeadline(time.Now()) })
	defer stop()
	deadline, _ := ctx.Deadline()
	if err := conn.SetDeadline(deadline); err != nil {
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}

	if tcp {
		query = append(binary.BigEndian.AppendUint16(nil, uint16(len(query))), query...)
	}
	if n, err := conn.Write(query); err != nil {
		return nil, err
	} else if n != len(query) {
		return nil, io.ErrShortWrite
	}

	var response []byte
	if tcp {
		var length uint16
		if err := binary.Read(conn, binary.BigEndian, &length); err != nil {
			return nil, err
		}
		response = make([]byte, length)
		if _, err := io.ReadFull(conn, response); err != nil {
			return nil, err
		}
	} else {
		var buf [4096]byte
		n, err := conn.Read(buf[:])
		if err != nil {
			return nil, err
		}
		response = buf[:n]
	}
	var p dnsmessage.Parser
	hdr, err := p.Start(response)
	if err != nil {
		return nil, err
	}
	if hdr.ID != txID || !hdr.Response || hdr.OpCode != 0 {
		return nil, errors.New("unexpected DNS reply")
	}
	q, err := p.Question()
	if err != nil || q.Type != dnsmessage.TypeA || q.Class != dnsmessage.ClassINET || !strings.EqualFold(q.Name.String(), name.String()) {
		return nil, errors.New("unexpected DNS question")
	}
	if _, err := p.Question(); err != dnsmessage.ErrSectionDone {
		return nil, errors.New("unexpected DNS question count")
	}
	if hdr.Truncated {
		if tcp {
			return nil, errors.New("truncated TCP DNS reply")
		}
		return t.queryDNSServer(ctx, server, txID, name, query, true)
	}
	if hdr.RCode != dnsmessage.RCodeSuccess {
		return nil, fmt.Errorf("DNS rcode %v", hdr.RCode)
	}
	return answerIPv4(&p, name)
}

// Only follow A records reachable from the question. Records may be unordered.
func answerIPv4(p *dnsmessage.Parser, name dnsmessage.Name) ([]string, error) {
	aliases := make(map[string]string)
	addrs := make(map[string][]string)
	for {
		h, err := p.AnswerHeader()
		if errors.Is(err, dnsmessage.ErrSectionDone) {
			break
		}
		if err != nil {
			return nil, err
		}
		owner := strings.ToLower(h.Name.String())
		switch {
		case h.Class == dnsmessage.ClassINET && h.Type == dnsmessage.TypeA:
			a, err := p.AResource()
			if err != nil {
				return nil, err
			}
			addrs[owner] = append(addrs[owner], netip.AddrFrom4(a.A).String())
		case h.Class == dnsmessage.ClassINET && h.Type == dnsmessage.TypeCNAME:
			c, err := p.CNAMEResource()
			if err != nil {
				return nil, err
			}
			target := strings.ToLower(c.CNAME.String())
			if prev, ok := aliases[owner]; ok && prev != target {
				return nil, errors.New("ambiguous DNS alias")
			}
			aliases[owner] = target
		default:
			if err := p.SkipAnswer(); err != nil {
				return nil, err
			}
		}
	}
	owner := strings.ToLower(name.String())
	for hops := 0; hops <= 8; hops++ {
		target, ok := aliases[owner]
		if !ok {
			if len(addrs[owner]) == 0 {
				return nil, errors.New("no matching A records")
			}
			return addrs[owner], nil
		}
		if len(addrs[owner]) != 0 {
			return nil, errors.New("conflicting A and CNAME records")
		}
		owner = target
	}
	return nil, errors.New("DNS alias chain too long")
}
