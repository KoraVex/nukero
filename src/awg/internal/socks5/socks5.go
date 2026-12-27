// Package socks5 implements the loopback SOCKS5 front-end of nukero-awg
// (RFC 1928, no authentication): CONNECT and UDP ASSOCIATE. The UDP relay
// shares the TCP listener's address (127.0.0.1:18088), which is what the PF
// rules for GID 889 expect.
//
// Destinations are never logged.
package socks5

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"nukero.local/awg/internal/upstream"
)

const (
	version5 = 0x05

	methodNoAuth       = 0x00
	methodNoAcceptable = 0xff

	cmdConnect      = 0x01
	cmdBind         = 0x02
	cmdUDPAssociate = 0x03

	atypIPv4   = 0x01
	atypDomain = 0x03
	atypIPv6   = 0x04

	repSucceeded          = 0x00
	repGeneralFailure     = 0x01
	repNetworkUnreachable = 0x03
	repHostUnreachable    = 0x04
	repConnectionRefused  = 0x05
	repTTLExpired         = 0x06
	repCommandUnsupported = 0x07
	repAddressUnsupported = 0x08
)

// Defaults for limits and timeouts.
const (
	DefaultMaxConns     = 4096
	DefaultMaxUDPFlows  = 1024
	DefaultUDPIdle      = 120 * time.Second
	handshakeTimeout    = 15 * time.Second
	maxUDPDatagramBytes = 65535
	// A read sees a reassembled UDP payload. Reserve the SOCKS header too.
	maxIPv4Payload   = 65535 - 20 - 8
	flowReadBufBytes = maxIPv4Payload + 10
)

// Server is a SOCKS5 server bound to one TCP listener and one UDP socket on
// the same loopback address.
type Server struct {
	Dialer   *upstream.Dialer
	Conns    *upstream.Limiter // shared TCP connection budget
	MaxFlows int
	UDPIdle  time.Duration
	// ErrorLog receives rare operational errors (never destinations).
	ErrorLog func(format string, args ...any)

	tcpLn  net.Listener
	udp    *net.UDPConn
	ctx    context.Context
	cancel context.CancelFunc
	wg     sync.WaitGroup

	mu                sync.RWMutex
	assocs            map[*association]struct{}
	unbound           []*association // FIFO of associations without a bound source
	sources           map[netip.AddrPort]*association
	flows             map[flowKey]*udpFlow
	pending           map[flowKey]bool
	busySources       map[netip.AddrPort]struct{} // scratch space for reapSourcesLocked
	flowCount         atomic.Int64
	droppedUDPReplies atomic.Uint64
	ownerlessCount    atomic.Int64
	tcpConnCount      atomic.Int64
	touchGranNs       int64
	closed            bool
}

type association struct {
	declared netip.AddrPort // client-declared UDP source (port 0 = unknown)
	sources  map[netip.AddrPort]struct{}
}

type flowKey struct {
	src    netip.AddrPort
	dst    netip.AddrPort // populated for IP destinations (zero allocations)
	domain string         // populated only for domain destinations
	port   uint16         // populated only when domain != ""
}

var flowBufPool = sync.Pool{
	New: func() any { b := make([]byte, flowReadBufBytes); return &b },
}

type udpFlow struct {
	key      flowKey
	conn     net.Conn
	replyHdr [10]byte
	lastUsed atomic.Int64
}

func (f *udpFlow) touch(granularityNs int64) {
	now := time.Now().UnixNano()
	prev := f.lastUsed.Load()
	if now-prev >= granularityNs {
		f.lastUsed.Store(now)
	}
}

// Serve starts accepting on ln and relaying UDP on udp. Both must be bound to
// the same loopback address. It returns immediately; call Close to stop.
func (s *Server) Serve(ln net.Listener, udp *net.UDPConn) {
	s.tcpLn = ln
	s.udp = udp
	s.ctx, s.cancel = context.WithCancel(context.Background())
	s.assocs = make(map[*association]struct{})
	s.sources = make(map[netip.AddrPort]*association)
	s.flows = make(map[flowKey]*udpFlow)
	s.pending = make(map[flowKey]bool)
	if s.MaxFlows <= 0 {
		s.MaxFlows = DefaultMaxUDPFlows
	}
	if s.UDPIdle <= 0 {
		s.UDPIdle = DefaultUDPIdle
	}
	gran := s.UDPIdle / 2
	if gran > time.Second {
		gran = time.Second
	}
	s.touchGranNs = gran.Nanoseconds()
	if s.Conns == nil {
		s.Conns = upstream.NewLimiter(DefaultMaxConns)
	}
	s.wg.Add(3)
	go s.acceptLoop()
	go s.udpLoop()
	go s.reapLoop()
}

// Close stops the listeners and all flows; in-flight TCP relays are closed.
func (s *Server) Close() error {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil
	}
	s.closed = true
	flows := make([]*udpFlow, 0, len(s.flows))
	for _, f := range s.flows {
		flows = append(flows, f)
	}
	s.mu.Unlock()
	s.cancel()
	_ = s.tcpLn.Close()
	_ = s.udp.Close()
	for _, f := range flows {
		_ = f.conn.Close()
	}
	s.wg.Wait()
	return nil
}

// TCPConns reports live TCP sessions (CONNECT and UDP ASSOCIATE controls).
func (s *Server) TCPConns() int64 { return s.tcpConnCount.Load() }

// DroppedUDPReplies counts replies that cannot be sent intact to the client.
func (s *Server) DroppedUDPReplies() uint64 { return s.droppedUDPReplies.Load() }

// UDPFlows reports live UDP flows.
func (s *Server) UDPFlows() int64 { return s.flowCount.Load() }

func (s *Server) logf(format string, args ...any) {
	if s.ErrorLog != nil {
		s.ErrorLog(format, args...)
	}
}

func (s *Server) acceptLoop() {
	defer s.wg.Done()
	var tempDelay time.Duration
	for {
		c, err := s.tcpLn.Accept()
		if err != nil {
			if s.ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				return
			}
			// Transient (EMFILE, ENOBUFS, ...): back off and keep serving.
			tempDelay = backoff(tempDelay)
			if !errors.Is(err, syscall.EMFILE) && !errors.Is(err, syscall.ENFILE) {
				s.logf("socks5: accept failed: %v", err)
			}
			select {
			case <-time.After(tempDelay):
			case <-s.ctx.Done():
				return
			}
			continue
		}
		tempDelay = 0
		if !s.Conns.TryAcquire() {
			_ = c.Close()
			continue
		}
		s.tcpConnCount.Add(1)
		s.wg.Add(1)
		go func() {
			defer s.wg.Done()
			defer s.Conns.Release()
			defer s.tcpConnCount.Add(-1)
			s.handleConn(c)
		}()
	}
}

func backoff(d time.Duration) time.Duration {
	if d == 0 {
		return 5 * time.Millisecond
	}
	d *= 2
	if d > time.Second {
		d = time.Second
	}
	return d
}

func (s *Server) handleConn(c net.Conn) {
	closeOnCancel := context.AfterFunc(s.ctx, func() { _ = c.Close() })
	defer closeOnCancel()
	defer c.Close()

	_ = c.SetDeadline(time.Now().Add(handshakeTimeout))
	if err := negotiate(c); err != nil {
		return
	}
	cmd, ip, host, port, err := readRequest(c)
	if err != nil {
		if errors.Is(err, errUnsupportedAddr) {
			_ = writeReply(c, repAddressUnsupported, netip.AddrPort{})
		}
		return
	}
	switch cmd {
	case cmdConnect:
		s.handleConnect(c, ip, host, port)
	case cmdUDPAssociate:
		s.handleAssociate(c, ip, host, port)
	default:
		_ = writeReply(c, repCommandUnsupported, netip.AddrPort{})
	}
}

var (
	errUnsupportedAddr = errors.New("socks5: unsupported address type")
	errProtocol        = errors.New("socks5: protocol error")
	replyNoAuth        = []byte{version5, methodNoAuth}
	replyNoAcceptable  = []byte{version5, methodNoAcceptable}
)

func negotiate(c net.Conn) error {
	var hdr [2]byte
	if _, err := io.ReadFull(c, hdr[:]); err != nil {
		return err
	}
	if hdr[0] != version5 || hdr[1] == 0 {
		return errProtocol
	}
	var methodsBuf [256]byte
	methods := methodsBuf[:hdr[1]]
	if _, err := io.ReadFull(c, methods); err != nil {
		return err
	}
	for _, m := range methods {
		if m == methodNoAuth {
			_, err := c.Write(replyNoAuth)
			return err
		}
	}
	_, _ = c.Write(replyNoAcceptable)
	return errProtocol
}

// readRequest returns the command and the destination. For IPv4 addresses ip is
// valid and host is empty (zero allocations); for domain names host is set.
func readRequest(c net.Conn) (cmd byte, ip netip.Addr, host string, port uint16, err error) {
	var hdr [4]byte
	if _, err = io.ReadFull(c, hdr[:]); err != nil {
		return
	}
	if hdr[0] != version5 || hdr[2] != 0 {
		err = errProtocol
		return
	}
	cmd = hdr[1]
	ip, host, port, err = readAddr(c, hdr[3])
	return
}

func readAddr(r io.Reader, atyp byte) (netip.Addr, string, uint16, error) {
	var ip netip.Addr
	var host string
	switch atyp {
	case atypIPv4:
		var b [4]byte
		if _, err := io.ReadFull(r, b[:]); err != nil {
			return netip.Addr{}, "", 0, err
		}
		ip = netip.AddrFrom4(b)
	case atypDomain:
		var l [1]byte
		if _, err := io.ReadFull(r, l[:]); err != nil {
			return netip.Addr{}, "", 0, err
		}
		if l[0] == 0 {
			return netip.Addr{}, "", 0, errProtocol
		}
		var buf [256]byte
		b := buf[:l[0]]
		if _, err := io.ReadFull(r, b); err != nil {
			return netip.Addr{}, "", 0, err
		}
		host = string(b)
	case atypIPv6:
		var b [18]byte
		if _, err := io.ReadFull(r, b[:]); err != nil {
			return netip.Addr{}, "", 0, err
		}
		return netip.Addr{}, "", 0, errUnsupportedAddr
	default:
		return netip.Addr{}, "", 0, errProtocol
	}
	var p [2]byte
	if _, err := io.ReadFull(r, p[:]); err != nil {
		return netip.Addr{}, "", 0, err
	}
	return ip, host, binary.BigEndian.Uint16(p[:]), nil
}

func writeReply(w io.Writer, rep byte, bound netip.AddrPort) error {
	var b = [10]byte{version5, rep, 0x00, atypIPv4, 0, 0, 0, 0, 0, 0}
	if bound.Addr().Is4() {
		a := bound.Addr().As4()
		copy(b[4:8], a[:])
		binary.BigEndian.PutUint16(b[8:10], bound.Port())
	}
	_, err := w.Write(b[:])
	return err
}

func replyFor(err error) byte {
	switch {
	case errors.Is(err, upstream.ErrAddressType):
		return repAddressUnsupported
	case errors.Is(err, upstream.ErrRefused):
		return repConnectionRefused
	case errors.Is(err, upstream.ErrHostUnreachable), errors.Is(err, upstream.ErrBadAddress):
		return repHostUnreachable
	case errors.Is(err, upstream.ErrTimeout):
		return repTTLExpired
	default:
		return repGeneralFailure
	}
}

func (s *Server) handleConnect(c net.Conn, ip netip.Addr, host string, port uint16) {
	var out net.Conn
	var err error
	if ip.IsValid() {
		out, err = s.Dialer.DialTCPAddr(s.ctx, netip.AddrPortFrom(ip, port))
	} else {
		out, err = s.Dialer.DialTCP(s.ctx, host, port)
	}
	if err != nil {
		_ = writeReply(c, replyFor(err), netip.AddrPort{})
		return
	}
	var bound netip.AddrPort
	if la, ok := out.LocalAddr().(*net.TCPAddr); ok {
		bound = la.AddrPort()
	}
	if err := writeReply(c, repSucceeded, bound); err != nil {
		_ = out.Close()
		return
	}
	_ = c.SetDeadline(time.Time{})
	stop := context.AfterFunc(s.ctx, func() { _ = out.Close() })
	defer stop()
	upstream.Relay(c, out)
}

func (s *Server) handleAssociate(c net.Conn, ip netip.Addr, host string, port uint16) {
	a := &association{sources: make(map[netip.AddrPort]struct{})}
	if !ip.IsValid() && host != "" {
		if parsed, err := netip.ParseAddr(host); err == nil {
			ip = parsed
		}
	}
	if ip.IsValid() && ip.IsLoopback() && port != 0 {
		a.declared = netip.AddrPortFrom(ip, port)
	}
	relay := s.udp.LocalAddr().(*net.UDPAddr).AddrPort()

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.assocs[a] = struct{}{}
	if !a.declared.IsValid() {
		s.unbound = append(s.unbound, a)
	}
	s.mu.Unlock()
	defer s.dropAssociation(a)

	if err := writeReply(c, repSucceeded, relay); err != nil {
		return
	}
	_ = c.SetDeadline(time.Time{})
	// The association lives as long as the control connection.
	_, _ = io.Copy(io.Discard, c)
}

func (s *Server) dropAssociation(a *association) {
	s.mu.Lock()
	delete(s.assocs, a)
	for i, u := range s.unbound {
		if u == a {
			s.unbound = append(s.unbound[:i], s.unbound[i+1:]...)
			break
		}
	}
	var doomed []*udpFlow
	if len(s.assocs) == 0 {
		// Extra UDP sources share the lifetime of the control sessions.
		// Keep pending reservations until their goroutines finish, but
		// prevent stale dials publishing after a source port is reused.
		clear(s.sources)
		s.ownerlessCount.Store(0)
		for k := range s.pending {
			s.pending[k] = false
		}
		for _, f := range s.flows {
			doomed = append(doomed, f)
		}
		clear(s.flows)
	}
	for src := range a.sources {
		delete(s.sources, src)
		for k, f := range s.flows {
			if k.src == src {
				delete(s.flows, k)
				doomed = append(doomed, f)
			}
		}
	}
	s.mu.Unlock()
	for _, f := range doomed {
		_ = f.conn.Close()
	}
}

// bindSource attaches a UDP source to an association. It reports false when
// no association is alive (the datagram is then dropped).
func (s *Server) bindSourceLocked(src netip.AddrPort) bool {
	if _, ok := s.sources[src]; ok {
		return true
	}
	if len(s.assocs) == 0 {
		return false
	}
	var owner *association
	for a := range s.assocs {
		if a.declared == src {
			owner = a
			break
		}
	}
	if owner == nil && len(s.unbound) > 0 {
		owner = s.unbound[0]
		s.unbound = s.unbound[1:]
	}
	if owner == nil {
		// Live associations exist but none is free: accept without a
		// lifecycle owner; the idle reaper closes the flows.
		s.sources[src] = nil
		s.ownerlessCount.Add(1)
		return true
	}
	owner.sources[src] = struct{}{}
	s.sources[src] = owner
	return true
}

func (s *Server) udpLoop() {
	defer s.wg.Done()
	buf := make([]byte, maxUDPDatagramBytes)
	for {
		n, src, err := s.udp.ReadFromUDPAddrPort(buf)
		if err != nil {
			if s.ctx.Err() != nil {
				return
			}
			var ne net.Error
			if errors.As(err, &ne) && ne.Timeout() {
				continue
			}
			if errors.Is(err, net.ErrClosed) {
				return
			}
			continue
		}
		src = netip.AddrPortFrom(src.Addr().Unmap(), src.Port())
		if !src.Addr().IsLoopback() {
			continue
		}
		s.handleDatagram(src, buf[:n])
	}
}

// parseDatagram splits a SOCKS5 UDP request header from the payload without heap
// allocations for IPv4/IPv6 destinations.
func parseDatagram(p []byte) (ip netip.Addr, domain string, port uint16, hdrLen int, err error) {
	if len(p) < 4 || p[0] != 0 || p[1] != 0 {
		return netip.Addr{}, "", 0, 0, errProtocol
	}
	if p[2] != 0 {
		return netip.Addr{}, "", 0, 0, errProtocol // fragmentation is not supported
	}
	switch p[3] {
	case atypIPv4:
		if len(p) < 10 {
			return netip.Addr{}, "", 0, 0, errProtocol
		}
		var a [4]byte
		copy(a[:], p[4:8])
		return netip.AddrFrom4(a), "", binary.BigEndian.Uint16(p[8:10]), 10, nil
	case atypDomain:
		if len(p) < 5 {
			return netip.Addr{}, "", 0, 0, errProtocol
		}
		n := int(p[4])
		if n == 0 || len(p) < 7+n {
			return netip.Addr{}, "", 0, 0, errProtocol
		}
		return netip.Addr{}, string(p[5 : 5+n]), binary.BigEndian.Uint16(p[5+n : 7+n]), 7 + n, nil
	case atypIPv6:
		if len(p) < 22 {
			return netip.Addr{}, "", 0, 0, errProtocol
		}
		var a [16]byte
		copy(a[:], p[4:20])
		return netip.AddrFrom16(a), "", binary.BigEndian.Uint16(p[20:22]), 22, nil
	default:
		return netip.Addr{}, "", 0, 0, upstream.ErrAddressType
	}
}

func (s *Server) handleDatagram(src netip.AddrPort, p []byte) {
	ip, domain, port, hdrLen, err := parseDatagram(p)
	if err != nil || port == 0 {
		return
	}
	payload := p[hdrLen:]
	var key flowKey
	if ip.IsValid() {
		ip = ip.Unmap()
		if !ip.Is4() {
			return
		}
		key = flowKey{src: src, dst: netip.AddrPortFrom(ip, port)}
	} else {
		key = flowKey{src: src, domain: domain, port: port}
	}

	// Fast path: flow already open (src was bound when flow opened, and dropAssociation
	// removes both sources and flows under mu.Lock). Single map lookup under RLock, 0 allocs.
	s.mu.RLock()
	if !s.closed {
		if f := s.flows[key]; f != nil {
			s.mu.RUnlock()
			f.touch(s.touchGranNs)
			_, _ = f.conn.Write(payload)
			return
		}
	}
	s.mu.RUnlock()

	if !ip.IsValid() {
		if parsed, err := netip.ParseAddr(domain); err == nil {
			ip = parsed.Unmap()
			if !ip.Is4() {
				return
			}
		}
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	if f := s.flows[key]; f != nil {
		s.mu.Unlock()
		f.touch(s.touchGranNs)
		_, _ = f.conn.Write(payload)
		return
	}
	// Reserve the source and flow budget atomically through DNS and DialUDP.
	if _, busy := s.pending[key]; busy || len(s.flows)+len(s.pending) >= s.MaxFlows || !s.bindSourceLocked(src) {
		s.mu.Unlock()
		return
	}
	owner := s.sources[src]
	s.pending[key] = true
	s.mu.Unlock()

	if ip.IsValid() {
		if f := s.openFlow(key, ip, port, owner); f != nil {
			_, _ = f.conn.Write(payload)
		}
		return
	}
	// Resolve domains inside the tunnel without blocking the shared socket.
	data := append([]byte(nil), payload...)
	s.wg.Add(1)
	go func() {
		defer s.wg.Done()
		ctx, cancel := context.WithTimeout(s.ctx, upstream.DialTimeout)
		resolved, err := s.Dialer.ResolveIPv4(ctx, domain)
		cancel()
		if err != nil {
			s.finishPending(key)
			return
		}
		if f := s.openFlow(key, resolved, port, owner); f != nil {
			_, _ = f.conn.Write(data)
		}
	}()
}

func (s *Server) finishPending(key flowKey) {
	s.mu.Lock()
	delete(s.pending, key)
	s.mu.Unlock()
}

func (s *Server) openFlow(key flowKey, ip netip.Addr, port uint16, owner *association) *udpFlow {
	dst := netip.AddrPortFrom(ip, port)
	conn, err := s.Dialer.Net.DialUDP(dst)
	if err != nil {
		s.finishPending(key)
		return nil
	}
	var hdr [10]byte
	a := ip.As4()
	hdr[3] = atypIPv4
	copy(hdr[4:8], a[:])
	binary.BigEndian.PutUint16(hdr[8:10], port)
	f := &udpFlow{key: key, conn: conn, replyHdr: hdr}
	f.lastUsed.Store(time.Now().UnixNano())

	s.mu.Lock()
	valid := s.pending[key]
	delete(s.pending, key)
	if !valid || s.closed || len(s.flows) >= s.MaxFlows {
		s.mu.Unlock()
		_ = conn.Close()
		return nil
	}
	if current, bound := s.sources[key.src]; !bound || current != owner {
		// The owning association went away while we were dialing.
		s.mu.Unlock()
		_ = conn.Close()
		return nil
	}
	s.flows[key] = f
	s.flowCount.Add(1)
	s.mu.Unlock()

	s.wg.Add(1)
	go s.flowReader(f)
	return f
}

func (s *Server) flowReader(f *udpFlow) {
	defer s.wg.Done()
	defer s.removeFlow(f)
	bp := flowBufPool.Get().(*[]byte)
	defer flowBufPool.Put(bp)
	buf := *bp
	copy(buf, f.replyHdr[:])
	room := buf[len(f.replyHdr):]
	for {
		n, err := f.conn.Read(room)
		if err != nil {
			return
		}
		f.touch(s.touchGranNs)
		size := len(f.replyHdr) + n
		if size > maxIPv4Payload {
			s.droppedUDPReplies.Add(1)
			continue
		}
		if _, err := s.udp.WriteToUDPAddrPort(buf[:size], f.key.src); err != nil {
			if s.ctx.Err() != nil {
				return
			}
			s.droppedUDPReplies.Add(1)
		}
	}
}

func (s *Server) removeFlow(f *udpFlow) {
	_ = f.conn.Close()
	s.mu.Lock()
	if cur, ok := s.flows[f.key]; ok && cur == f {
		delete(s.flows, f.key)
	}
	s.mu.Unlock()
	s.flowCount.Add(-1)
}

func (s *Server) reapLoop() {
	defer s.wg.Done()
	interval := s.UDPIdle / 4
	if interval > 10*time.Second {
		interval = 10 * time.Second
	}
	if interval < 10*time.Millisecond {
		interval = 10 * time.Millisecond
	}
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		select {
		case <-s.ctx.Done():
			return
		case now := <-t.C:
			if s.flowCount.Load() == 0 && s.ownerlessCount.Load() == 0 {
				continue
			}
			deadline := now.Add(-s.UDPIdle).UnixNano()

			// RLock pre-check so active UDP traffic is not stalled by a write lock when nothing is idle.
			needsWork := s.ownerlessCount.Load() > 0
			if !needsWork {
				s.mu.RLock()
				for _, f := range s.flows {
					if f.lastUsed.Load() < deadline {
						needsWork = true
						break
					}
				}
				s.mu.RUnlock()
			}
			if !needsWork {
				continue
			}

			var idle []*udpFlow
			s.mu.Lock()
			for k, f := range s.flows {
				if f.lastUsed.Load() < deadline {
					delete(s.flows, k)
					idle = append(idle, f)
				}
			}
			s.reapSourcesLocked()
			s.mu.Unlock()
			for _, f := range idle {
				_ = f.conn.Close()
			}
		}
	}
}

// reapSourcesLocked forgets unowned sources only after both active flows
// and in-flight lookups/dials have finished. Caller holds mu for writing.
func (s *Server) reapSourcesLocked() {
	if s.ownerlessCount.Load() == 0 {
		return
	}
	if s.busySources == nil {
		s.busySources = make(map[netip.AddrPort]struct{}, len(s.flows)+len(s.pending))
	}
	busy := s.busySources
	clear(busy)
	for k := range s.flows {
		busy[k.src] = struct{}{}
	}
	for k := range s.pending {
		busy[k.src] = struct{}{}
	}
	for src, owner := range s.sources {
		if _, ok := busy[src]; owner == nil && !ok {
			delete(s.sources, src)
			s.ownerlessCount.Add(-1)
		}
	}
}
