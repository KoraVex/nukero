package socks5

import (
	"bytes"
	"errors"
	"io"
	"net"
	"net/netip"
	"syscall"
	"testing"
	"time"

	"nukero.local/awg/internal/testnet"
	"nukero.local/awg/internal/upstream"
)

func startServer(t testing.TB, hosts map[string][]string, idle time.Duration) (*Server, string) {
	t.Helper()
	ln, udp := listenPair(t)
	s := &Server{
		Dialer:   &upstream.Dialer{Net: &testnet.Loopback{Hosts: hosts}, Timeout: 2 * time.Second},
		MaxFlows: 8,
		UDPIdle:  idle,
	}
	s.Serve(ln, udp)
	t.Cleanup(func() { s.Close() })
	return s, ln.Addr().String()
}

func listenPair(t testing.TB) (net.Listener, *net.UDPConn) {
	t.Helper()
	// The OS assigns ephemeral TCP ports independently of UDP. Retry only
	// a collision while reserving the same port for both transports.
	var ln net.Listener
	var udp *net.UDPConn
	for attempt := 0; ; attempt++ {
		var err error
		ln, err = net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		addr := ln.Addr().(*net.TCPAddr).AddrPort()
		udp, err = net.ListenUDP("udp4", net.UDPAddrFromAddrPort(addr))
		if err == nil {
			break
		}
		ln.Close()
		if !errors.Is(err, syscall.EADDRINUSE) || attempt >= 7 {
			t.Fatal(err)
		}
	}
	return ln, udp
}

func roundTrip(t *testing.T, c net.Conn, msg []byte) {
	t.Helper()
	if _, err := c.Write(msg); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, len(msg))
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.ReadFull(c, got); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, msg) {
		t.Fatalf("echo mismatch")
	}
}

func TestConnectIPv4AndDomain(t *testing.T) {
	echo, stop, err := testnet.TCPEcho()
	if err != nil {
		t.Fatal(err)
	}
	defer stop()
	_, proxy := startServer(t, map[string][]string{"echo.example.com": {"2001:db8::1", echo.Addr().String()}}, time.Minute)

	c, rep, err := testnet.SocksConnect(proxy, echo.Addr().String(), echo.Port())
	if err != nil || rep != 0 {
		t.Fatalf("connect ipv4: rep=%d err=%v", rep, err)
	}
	roundTrip(t, c, []byte("hello over socks"))
	c.Close()

	c, rep, err = testnet.SocksConnect(proxy, "echo.example.com", echo.Port())
	if err != nil || rep != 0 {
		t.Fatalf("connect domain: rep=%d err=%v", rep, err)
	}
	roundTrip(t, c, bytes.Repeat([]byte("x"), 200_000))
	c.Close()
}

func TestConnectHalfClose(t *testing.T) {
	echo, stop, _ := testnet.TCPEcho()
	defer stop()
	_, proxy := startServer(t, nil, time.Minute)
	c, rep, err := testnet.SocksConnect(proxy, echo.Addr().String(), echo.Port())
	if err != nil || rep != 0 {
		t.Fatalf("rep=%d err=%v", rep, err)
	}
	defer c.Close()
	_, _ = c.Write([]byte("bye"))
	_ = c.(*net.TCPConn).CloseWrite()
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	got, err := io.ReadAll(c)
	if err != nil || string(got) != "bye" {
		t.Fatalf("half-close: %q %v", got, err)
	}
}

func TestConnectErrors(t *testing.T) {
	_, proxy := startServer(t, map[string][]string{"v6only.example.com": {"2001:db8::1"}}, time.Minute)

	// IPv6 destination: address type not supported, answered quickly.
	c, err := net.Dial("tcp4", proxy)
	if err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	rep, _, err := testnet.SocksRequest(c, 1, 4, make([]byte, 16), 443)
	c.Close()
	if err != nil || rep != repAddressUnsupported {
		t.Fatalf("ipv6: rep=%d err=%v", rep, err)
	}
	if time.Since(start) > time.Second {
		t.Fatal("ipv6 rejection was not immediate")
	}

	if _, rep, _ := testnet.SocksConnect(proxy, "v6only.example.com", 443); rep != repAddressUnsupported {
		t.Fatalf("v6-only name: rep=%d", rep)
	}
	if _, rep, _ := testnet.SocksConnect(proxy, "missing.example.com", 443); rep != repHostUnreachable {
		t.Fatalf("unknown name: rep=%d", rep)
	}
	// Refused: a port nobody listens on.
	ln, _ := net.Listen("tcp4", "127.0.0.1:0")
	dead := ln.Addr().(*net.TCPAddr).AddrPort()
	ln.Close()
	if _, rep, _ := testnet.SocksConnect(proxy, dead.Addr().String(), dead.Port()); rep != repConnectionRefused {
		t.Fatalf("refused: rep=%d", rep)
	}

	// BIND is not supported.
	c, _ = net.Dial("tcp4", proxy)
	rep, _, err = testnet.SocksRequest(c, cmdBind, 1, []byte{127, 0, 0, 1}, 80)
	c.Close()
	if err != nil || rep != repCommandUnsupported {
		t.Fatalf("bind: rep=%d err=%v", rep, err)
	}
}

func TestMethodNegotiation(t *testing.T) {
	_, proxy := startServer(t, nil, time.Minute)
	c, err := net.Dial("tcp4", proxy)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	// Username/password only: must be refused with 0xFF.
	_, _ = c.Write([]byte{5, 1, 2})
	var r [2]byte
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.ReadFull(c, r[:]); err != nil || r != [2]byte{5, 0xff} {
		t.Fatalf("got %v %v", r, err)
	}
	// Wrong version: connection closed without a reply.
	c2, _ := net.Dial("tcp4", proxy)
	defer c2.Close()
	_, _ = c2.Write([]byte{4, 1, 0})
	_ = c2.SetReadDeadline(time.Now().Add(5 * time.Second))
	if n, _ := c2.Read(r[:]); n != 0 {
		t.Fatalf("socks4 greeting answered")
	}
}

func TestUDPAssociate(t *testing.T) {
	echo, stop, err := testnet.UDPEcho()
	if err != nil {
		t.Fatal(err)
	}
	defer stop()
	s, proxy := startServer(t, map[string][]string{"udp.example.com": {echo.Addr().String()}}, time.Minute)

	a, err := testnet.SocksAssociate(proxy)
	if err != nil {
		t.Fatal(err)
	}
	if a.Relay.String() != proxy {
		t.Fatalf("relay %s is not the listener address %s", a.Relay, proxy)
	}
	for i := 0; i < 50; i++ {
		msg := []byte{byte(i), 1, 2, 3}
		got, err := a.Exchange(echo.Addr().String(), echo.Port(), msg, 3*time.Second)
		if err != nil || !bytes.Equal(got, msg) {
			t.Fatalf("udp echo %d: %v", i, err)
		}
	}
	// Domain destination: the first datagram may be consumed while the name
	// resolves; retry until a reply arrives.
	ok := false
	for i := 0; i < 20 && !ok; i++ {
		got, err := a.Exchange("udp.example.com", echo.Port(), []byte("dns-name"), 300*time.Millisecond)
		ok = err == nil && string(got) == "dns-name"
	}
	if !ok {
		t.Fatal("udp to domain failed")
	}
	if s.UDPFlows() != 2 {
		t.Fatalf("flows = %d, want 2", s.UDPFlows())
	}
	// A second UDP socket can share the relay while the control is alive.
	extra, err := net.DialUDP("udp4", nil, net.UDPAddrFromAddrPort(a.Relay))
	if err != nil {
		t.Fatal(err)
	}
	defer extra.Close()
	shared := testnet.UDPAssociation{UDP: extra}
	if got, err := shared.Exchange(echo.Addr().String(), echo.Port(), []byte("shared"), time.Second); err != nil || string(got) != "shared" {
		t.Fatalf("shared source: %q %v", got, err)
	}
	// Closing the control connection ends the association and its flows.
	a.Ctrl.Close()
	deadline := time.Now().Add(3 * time.Second)
	for s.UDPFlows() != 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if s.UDPFlows() != 0 {
		t.Fatalf("flows not closed with association: %d", s.UDPFlows())
	}
	// With no association alive, datagrams are dropped.
	if _, err := a.Exchange(echo.Addr().String(), echo.Port(), []byte("late"), 300*time.Millisecond); err == nil {
		t.Fatal("datagram relayed without an association")
	}
	a.UDP.Close()
}

func TestUDPDropsFragmentsAndIPv6(t *testing.T) {
	echo, stop, _ := testnet.UDPEcho()
	defer stop()
	s, proxy := startServer(t, nil, time.Minute)
	a, err := testnet.SocksAssociate(proxy)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()

	frag := append(testnet.UDPHeader(1, echo.Addr().String(), echo.Port()), []byte("fragment")...)
	_, _ = a.UDP.Write(frag)
	v6 := append(testnet.UDPHeader(0, "2001:db8::1", 53), []byte("v6")...)
	_, _ = a.UDP.Write(v6)
	_ = a.UDP.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
	buf := make([]byte, 100)
	if n, err := a.UDP.Read(buf); err == nil {
		t.Fatalf("unexpected reply of %d bytes", n)
	}
	if s.UDPFlows() != 0 {
		t.Fatalf("flows opened for dropped datagrams: %d", s.UDPFlows())
	}
	// A normal datagram still works afterwards.
	if got, err := a.Exchange(echo.Addr().String(), echo.Port(), []byte("ok"), 3*time.Second); err != nil || string(got) != "ok" {
		t.Fatalf("normal datagram: %q %v", got, err)
	}
}

func TestUDPIdleReaper(t *testing.T) {
	echo, stop, _ := testnet.UDPEcho()
	defer stop()
	s, proxy := startServer(t, nil, 100*time.Millisecond)
	a, err := testnet.SocksAssociate(proxy)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	if _, err := a.Exchange(echo.Addr().String(), echo.Port(), []byte("x"), 3*time.Second); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(3 * time.Second)
	for s.UDPFlows() != 0 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if s.UDPFlows() != 0 {
		t.Fatal("idle flow not reaped")
	}
	// The source stays bound: a new datagram opens a new flow.
	if _, err := a.Exchange(echo.Addr().String(), echo.Port(), []byte("again"), 3*time.Second); err != nil {
		t.Fatal(err)
	}
}

func TestUDPFlowLimit(t *testing.T) {
	s, proxy := startServer(t, nil, time.Minute)
	a, err := testnet.SocksAssociate(proxy)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	var echos []netip.AddrPort
	for i := 0; i < 12; i++ {
		e, stop, _ := testnet.UDPEcho()
		defer stop()
		echos = append(echos, e)
	}
	for _, e := range echos {
		_, _ = a.Exchange(e.Addr().String(), e.Port(), []byte("p"), 200*time.Millisecond)
	}
	if n := s.UDPFlows(); n > int64(s.MaxFlows) {
		t.Fatalf("flows %d exceed limit %d", n, s.MaxFlows)
	}
}

func TestConnectionBudget(t *testing.T) {
	echo, stop, _ := testnet.TCPEcho()
	defer stop()
	ln, udp := listenPair(t)
	addr := ln.Addr().(*net.TCPAddr).AddrPort()
	s := &Server{Dialer: &upstream.Dialer{Net: &testnet.Loopback{}}, Conns: upstream.NewLimiter(1)}
	s.Serve(ln, udp)
	defer s.Close()

	c1, rep, err := testnet.SocksConnect(addr.String(), echo.Addr().String(), echo.Port())
	if err != nil || rep != 0 {
		t.Fatalf("first: %v", err)
	}
	defer c1.Close()
	// Over budget: the second connection is closed before negotiation.
	if c2, _, err := testnet.SocksConnect(addr.String(), echo.Addr().String(), echo.Port()); err == nil {
		c2.Close()
		t.Fatal("connection over budget accepted")
	}
}

func TestCloseIsPrompt(t *testing.T) {
	echo, stop, _ := testnet.TCPEcho()
	defer stop()
	ln, udp := listenPair(t)
	addr := ln.Addr().(*net.TCPAddr).AddrPort()
	s := &Server{Dialer: &upstream.Dialer{Net: &testnet.Loopback{}}}
	s.Serve(ln, udp)
	c, _, err := testnet.SocksConnect(addr.String(), echo.Addr().String(), echo.Port())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	a, err := testnet.SocksAssociate(addr.String())
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	start := time.Now()
	s.Close()
	if time.Since(start) > 2*time.Second {
		t.Fatal("Close took too long with live sessions")
	}
}

func TestOversizeReplyIsDropped(t *testing.T) {
	s, proxy := startServer(t, nil, time.Minute)
	echo, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer echo.Close()
	if err := echo.SetWriteBuffer(256 << 10); err != nil {
		t.Fatal(err)
	}
	a, err := testnet.SocksAssociate(proxy)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	dst := echo.LocalAddr().(*net.UDPAddr).AddrPort()
	if _, err := a.UDP.Write(append(testnet.UDPHeader(0, dst.Addr().String(), dst.Port()), 1)); err != nil {
		t.Fatal(err)
	}
	_ = echo.SetReadDeadline(time.Now().Add(time.Second))
	_, src, err := echo.ReadFromUDP(make([]byte, 16))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := echo.WriteToUDP(make([]byte, maxIPv4Payload), src); err != nil {
		t.Fatal(err)
	}
	if _, err := echo.WriteToUDP([]byte("next"), src); err != nil {
		t.Fatal(err)
	}
	_ = a.UDP.SetReadDeadline(time.Now().Add(2 * time.Second))
	buf := make([]byte, 65535)
	n, err := a.UDP.Read(buf)
	if err != nil || n != 14 || string(buf[10:n]) != "next" || s.DroppedUDPReplies() != 1 {
		t.Fatalf("reply length=%d drops=%d err=%v", n, s.DroppedUDPReplies(), err)
	}
}

func BenchmarkSOCKSUDP(b *testing.B) {
	echo, stop, err := testnet.UDPEcho()
	if err != nil {
		b.Fatal(err)
	}
	defer stop()
	for _, host := range []string{echo.Addr().String(), "udp.example.com"} {
		b.Run(host, func(b *testing.B) {
			_, proxy := startServer(b, map[string][]string{"udp.example.com": {echo.Addr().String()}}, time.Minute)
			a, err := testnet.SocksAssociate(proxy)
			if err != nil {
				b.Fatal(err)
			}
			defer a.Close()
			payload := bytes.Repeat([]byte{77}, 1200)
			if _, err := a.Exchange(host, echo.Port(), payload, 3*time.Second); err != nil {
				b.Fatal(err)
			}
			pkt := append(testnet.UDPHeader(0, host, echo.Port()), payload...)
			buf := make([]byte, 2048)
			b.SetBytes(int64(len(payload)))
			b.ReportAllocs()
			b.ResetTimer()
			for i := 0; i < b.N; i++ {
				if _, err := a.UDP.Write(pkt); err != nil {
					b.Fatal(err)
				}
				_ = a.UDP.SetReadDeadline(time.Now().Add(3 * time.Second))
				n, err := a.UDP.Read(buf)
				if err != nil || n != len(payload)+10 || !bytes.Equal(buf[10:n], payload) {
					b.Fatalf("reply length=%d err=%v", n, err)
				}
			}
		})
	}
}

func TestReapKeepsPendingSource(t *testing.T) {
	pending := netip.MustParseAddrPort("127.0.0.1:10001")
	unused := netip.MustParseAddrPort("127.0.0.1:10002")
	owned := netip.MustParseAddrPort("127.0.0.1:10003")
	key := flowKey{src: pending, domain: "example.com", port: 53}
	s := Server{sources: map[netip.AddrPort]*association{pending: nil, unused: nil, owned: {}}, pending: map[flowKey]bool{key: true}}
	s.ownerlessCount.Store(2)
	s.reapSourcesLocked()
	if _, ok := s.sources[pending]; !ok || len(s.sources) != 2 || s.sources[owned] == nil || s.ownerlessCount.Load() != 1 {
		t.Fatal("reaped a source during DNS resolution or retained an unused source")
	}
	delete(s.pending, key)
	s.reapSourcesLocked()
	if len(s.sources) != 1 || s.ownerlessCount.Load() != 0 {
		t.Fatal("source leaked after failed resolution")
	}
}

func BenchmarkReapSources(b *testing.B) {
	s := Server{sources: make(map[netip.AddrPort]*association), flows: make(map[flowKey]*udpFlow)}
	for i := 0; i < DefaultMaxUDPFlows; i++ {
		src := netip.AddrPortFrom(netip.MustParseAddr("127.0.0.1"), uint16(i+1))
		s.sources[src] = nil
		s.flows[flowKey{src: src}] = &udpFlow{}
	}
	s.ownerlessCount.Store(DefaultMaxUDPFlows)
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		s.reapSourcesLocked()
	}
	if len(s.sources) != DefaultMaxUDPFlows {
		b.Fatal("active sources removed")
	}
}
