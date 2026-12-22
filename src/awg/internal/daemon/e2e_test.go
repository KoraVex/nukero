package daemon

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"nukero.local/awg/internal/config"
	"nukero.local/awg/internal/status"
	"nukero.local/awg/internal/testnet"
)

// harness is a "server" AmneziaWG peer on its own netstack (HTTP, TCP echo,
// UDP echo and DNS inside) plus a client daemon.Run on loopback ports.
type harness struct {
	socks, http string
	statusPath  string
	secrets     []string
	logs        *syncBuffer
	cancel      context.CancelFunc
	done        chan error
	pair        *testnet.Pair
	netEvents   chan struct{}
	startedAt   time.Time
}

type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Printf(format string, args ...any) {
	s.mu.Lock()
	defer s.mu.Unlock()
	fmt.Fprintf(&s.b, format+"\n", args...)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

func newHarness(t testing.TB) *harness {
	t.Helper()
	return newHarnessFor(t, testnet.NewPair(t))
}

func newHarnessFor(t testing.TB, pair *testnet.Pair) *harness {
	return newHarnessWithInterval(t, pair, 200*time.Millisecond)
}

func newHarnessWithInterval(t testing.TB, pair *testnet.Pair, interval time.Duration) *harness {
	t.Helper()
	cfg := pair.Client
	v, err := config.Validate(cfg)
	if err != nil {
		t.Fatal(err)
	}
	h := &harness{
		socks: cfg.Listen.Socks, http: cfg.Listen.HTTP, statusPath: cfg.StatusPath,
		logs: &syncBuffer{}, done: make(chan error, 1), secrets: pair.Secrets,
		pair: pair, netEvents: make(chan struct{}, 1), startedAt: time.Now(),
	}
	ctx, cancel := context.WithCancel(context.Background())
	h.cancel = cancel
	ready := make(chan struct{})
	go func() {
		h.done <- Run(ctx, v, Options{StatusInterval: interval, ErrorLog: h.logs.Printf, Ready: ready, NetworkEvents: h.netEvents})
	}()
	select {
	case <-ready:
	case err := <-h.done:
		t.Fatalf("daemon failed to start: %v", err)
	case <-time.After(10 * time.Second):
		t.Fatal("daemon start timed out")
	}
	t.Cleanup(func() { h.stop(t) })
	return h
}

func (h *harness) stop(t testing.TB) {
	if h.cancel == nil {
		return
	}
	h.cancel()
	h.cancel = nil
	select {
	case err := <-h.done:
		if err != nil {
			t.Errorf("Run returned %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Error("daemon did not stop within 3 s")
	}
}

func readStatus(t testing.TB, path string) (status.Status, string) {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("status: %v", err)
	}
	var st status.Status
	if err := json.Unmarshal(data, &st); err != nil {
		t.Fatalf("status JSON: %v", err)
	}
	return st, string(data)
}

func TestEndToEnd(t *testing.T) {
	h := newHarness(t)

	t.Run("tcp bulk via socks", func(t *testing.T) {
		c, rep, err := testnet.SocksConnect(h.socks, testnet.ServerIP, 80)
		if err != nil || rep != 0 {
			t.Fatalf("connect: rep=%d err=%v", rep, err)
		}
		defer c.Close()
		start := time.Now()
		_, _ = io.WriteString(c, "GET /bulk HTTP/1.1\r\nHost: bulk\r\nConnection: close\r\n\r\n")
		resp, err := http.ReadResponse(bufio.NewReader(c), nil)
		if err != nil {
			t.Fatal(err)
		}
		n, err := io.Copy(io.Discard, resp.Body)
		if err != nil || n != testnet.BulkBytes {
			t.Fatalf("bulk: %d bytes, %v", n, err)
		}
		d := time.Since(start)
		t.Logf("%d MiB through SOCKS5 in %v (%.0f Mbit/s)", n>>20, d, float64(n)*8/d.Seconds()/1e6)
	})

	t.Run("socks domain resolved in tunnel", func(t *testing.T) {
		c, rep, err := testnet.SocksConnect(h.socks, testnet.TestDomain, 80)
		if err != nil || rep != 0 {
			t.Fatalf("connect: rep=%d err=%v", rep, err)
		}
		defer c.Close()
		_, _ = io.WriteString(c, "GET / HTTP/1.1\r\nHost: "+testnet.TestDomain+"\r\nConnection: close\r\n\r\n")
		body, _ := io.ReadAll(c)
		if !bytes.Contains(body, []byte("hello from "+testnet.TestDomain)) {
			t.Fatalf("unexpected body %q", body)
		}
	})

	t.Run("udp echo 1000 packets", func(t *testing.T) {
		a, err := testnet.SocksAssociate(h.socks)
		if err != nil {
			t.Fatal(err)
		}
		defer a.Close()
		// Send in windows of 50 and collect replies by content, so a late
		// reply never desynchronises the count.
		const total, window = 1000, 50
		received := make(map[string]bool, total)
		buf := make([]byte, 2048)
		for base := 0; base < total; base += window {
			for i := base; i < base+window; i++ {
				pkt := append(testnet.UDPHeader(0, testnet.ServerIP, 7), fmt.Sprintf("packet-%04d", i)...)
				if _, err := a.UDP.Write(pkt); err != nil {
					t.Fatal(err)
				}
			}
			deadline := time.Now().Add(5 * time.Second)
			for got := 0; got < window && time.Now().Before(deadline); {
				_ = a.UDP.SetReadDeadline(deadline)
				n, err := a.UDP.Read(buf)
				if err != nil {
					break
				}
				if n > 10 && !received[string(buf[10:n])] {
					received[string(buf[10:n])] = true
					got++
				}
			}
		}
		if lost := total - len(received); lost > 5 {
			t.Fatalf("%d of %d UDP packets lost", lost, total)
		}
	})

	t.Run("http connect and absolute-form", func(t *testing.T) {
		pu, _ := url.Parse("http://" + h.http)
		client := &http.Client{Transport: &http.Transport{Proxy: http.ProxyURL(pu)}, Timeout: 10 * time.Second}
		resp, err := client.Get("http://" + testnet.TestDomain + "/")
		if err != nil {
			t.Fatal(err)
		}
		body, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if string(body) != "hello from "+testnet.TestDomain {
			t.Fatalf("absolute-form body %q", body)
		}

		c, err := net.Dial("tcp4", h.http)
		if err != nil {
			t.Fatal(err)
		}
		defer c.Close()
		_, _ = io.WriteString(c, "CONNECT "+testnet.ServerIP+":7 HTTP/1.1\r\nHost: "+testnet.ServerIP+":7\r\n\r\n")
		br := bufio.NewReader(c)
		r, err := http.ReadResponse(br, &http.Request{Method: "CONNECT"})
		if err != nil || r.StatusCode != 200 {
			t.Fatalf("CONNECT: %v %v", r, err)
		}
		_, _ = io.WriteString(c, "ping through connect")
		got := make([]byte, len("ping through connect"))
		_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
		if _, err := io.ReadFull(br, got); err != nil || string(got) != "ping through connect" {
			t.Fatalf("echo %q %v", got, err)
		}
	})

	t.Run("status reports handshake without secrets", func(t *testing.T) {
		deadline := time.Now().Add(3 * time.Second)
		var st status.Status
		var raw string
		for time.Now().Before(deadline) {
			st, raw = readStatus(t, h.statusPath)
			if st.LastHandshakeUnix != 0 && st.RxBytes > testnet.BulkBytes {
				break
			}
			time.Sleep(50 * time.Millisecond)
		}
		if !st.Up || st.PID != os.Getpid() || st.LastHandshakeUnix == 0 || st.RxBytes < testnet.BulkBytes {
			t.Fatalf("status %+v", st)
		}
		if st.HandshakeRTTMs == nil || *st.HandshakeRTTMs < 0 || *st.HandshakeRTTMs > 2000 {
			t.Fatalf("handshake RTT not measured: %v", st.HandshakeRTTMs)
		}
		hs := time.Unix(st.LastHandshakeUnix, 0)
		now := time.Now()
		if hs.Before(h.startedAt.Add(-time.Second)) || hs.After(now.Add(time.Second)) {
			t.Fatalf("unexpected handshake time %v (expected within [%v, %v])", hs, h.startedAt.Add(-time.Second), now.Add(time.Second))
		}
		for _, s := range h.secrets {
			if strings.Contains(raw, s) {
				t.Fatal("status file contains key material")
			}
		}
		info, err := os.Stat(h.statusPath)
		if err != nil || info.Mode().Perm() != 0o644 {
			t.Fatalf("status mode %v %v", info.Mode(), err)
		}
	})

	h.stop(t)
	st, _ := readStatus(t, h.statusPath)
	if st.Up {
		t.Fatal("final status still says up")
	}
	logs := h.logs.String()
	for _, s := range h.secrets {
		if strings.Contains(logs, s) {
			t.Fatal("daemon log contains key material")
		}
	}
	for _, s := range []string{testnet.TestDomain, testnet.ServerIP + ":80", testnet.ServerIP + ":7"} {
		if strings.Contains(logs, s) {
			t.Fatalf("daemon log contains a destination (%s)", s)
		}
	}
}

func TestListenConflictFailsFast(t *testing.T) {
	busy, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer busy.Close()
	kp := testnet.NewKeyPair(t)
	b64 := base64.StdEncoding.EncodeToString
	v, err := config.Validate(&config.Config{
		Version:   1,
		Interface: config.Interface{PrivateKey: b64(kp.Priv), Addresses: []string{testnet.ClientIP + "/32"}, MTU: 1280, DNS: []string{testnet.ServerIP}},
		Peer:      config.Peer{PublicKey: b64(testnet.NewKeyPair(t).Pub), Endpoint: "203.0.113.10:443", AllowedIPs: []string{"0.0.0.0/0"}},
		Listen:    config.Listen{Socks: busy.Addr().String(), HTTP: "127.0.0.1:" + strconv.Itoa(int(testnet.FreePort(t, "tcp")))},
	})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := Run(ctx, v, Options{}); err == nil || !strings.Contains(err.Error(), "listen socks") {
		t.Fatalf("expected a listen error, got %v", err)
	}
}

func BenchmarkSocksThroughput(b *testing.B) {
	b.Run("AlignedOffsets", func(b *testing.B) {
		benchmarkSocksBulk(b, testnet.NewThroughputPair(b))
	})
	// Keep the original framing as a separate stress case. Its timing
	// includes stochastic retransmission delays on the local link.
	b.Run("MixedOffsets", func(b *testing.B) {
		benchmarkSocksBulk(b, testnet.NewPair(b))
	})
}

func benchmarkSocksBulk(b *testing.B, pair *testnet.Pair) {
	h := newHarnessFor(b, pair)
	b.SetBytes(testnet.BulkBytes)
	// Warm up: the first connection waits for the handshake.
	if c, rep, err := testnet.SocksConnect(h.socks, testnet.ServerIP, 7); err != nil || rep != 0 {
		b.Fatalf("warm-up: %v", err)
	} else {
		c.Close()
	}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		c, rep, err := testnet.SocksConnect(h.socks, testnet.ServerIP, 80)
		if err != nil || rep != 0 {
			b.Fatalf("connect: %v", err)
		}
		_, _ = io.WriteString(c, "GET /bulk HTTP/1.1\r\nHost: bulk\r\nConnection: close\r\n\r\n")
		resp, err := http.ReadResponse(bufio.NewReader(c), nil)
		if err != nil {
			b.Fatal(err)
		}
		if n, err := io.Copy(io.Discard, resp.Body); err != nil || n != testnet.BulkBytes {
			b.Fatalf("bulk: %d %v", n, err)
		}
		c.Close()
	}
}

// serverSeesClientPort returns the client's UDP source port as the server
// peer last saw it (the server follows authenticated packets).
func serverSeesClientPort(t testing.TB, h *harness) string {
	t.Helper()
	text, err := h.pair.Server.IpcGet()
	if err != nil {
		t.Fatal(err)
	}
	for _, line := range strings.Split(text, "\n") {
		if v, ok := strings.CutPrefix(line, "endpoint="); ok {
			_, port, _ := net.SplitHostPort(v)
			return port
		}
	}
	return ""
}

func fetchHello(t testing.TB, h *harness) {
	t.Helper()
	c, rep, err := testnet.SocksConnect(h.socks, testnet.TestDomain, 80)
	if err != nil || rep != 0 {
		t.Fatalf("connect: rep=%d err=%v", rep, err)
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(10 * time.Second))
	_, _ = io.WriteString(c, "GET / HTTP/1.1\r\nHost: "+testnet.TestDomain+"\r\nConnection: close\r\n\r\n")
	body, _ := io.ReadAll(c)
	if !bytes.Contains(body, []byte("hello from "+testnet.TestDomain)) {
		t.Fatalf("unexpected body %q", body)
	}
}

// TestNetworkChangeRebindsOntoNewPort: a route-socket event reopens the UDP
// socket on a new port (as a restart did in the live Wi-Fi switch test), the
// session survives and the server follows the client to the new port.
func TestNetworkChangeRebindsOntoNewPort(t *testing.T) {
	h := newHarness(t)
	fetchHello(t, h)
	before := serverSeesClientPort(t, h)
	if before == "" {
		t.Fatal("server has no client endpoint after traffic")
	}

	h.netEvents <- struct{}{}
	deadline := time.Now().Add(5 * time.Second)
	for !strings.Contains(h.logs.String(), "socket rebound (network-change)") {
		if time.Now().After(deadline) {
			t.Fatalf("no rebind logged; logs:\n%s", h.logs.String())
		}
		time.Sleep(20 * time.Millisecond)
	}

	fetchHello(t, h) // the session survives the rebind
	after := serverSeesClientPort(t, h)
	if after == "" || after == before {
		t.Fatalf("server endpoint port %q -> %q; want a new port", before, after)
	}
	if n := strings.Count(h.logs.String(), "socket rebound"); n != 1 {
		t.Fatalf("one event must rebind once, got %d", n)
	}
}

func TestReviewUDP(t *testing.T) {
	h := newHarness(t)
	a, err := testnet.SocksAssociate(h.socks)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	if err := a.UDP.SetWriteBuffer(256 << 10); err != nil {
		t.Fatal(err)
	}
	for _, size := range []int{1200, 4086, 4087, 8192, 32768, 65497} {
		payload := make([]byte, size)
		for i := range payload {
			payload[i] = byte(i)
		}
		got, err := a.Exchange(testnet.ServerIP, 7, payload, 4*time.Second)
		if err != nil || !bytes.Equal(got, payload) {
			t.Errorf("sent=%d received=%d err=%v", size, len(got), err)
		}
	}
}

func TestReviewDNS(t *testing.T) {
	p := testnet.NewPair(t)
	p.Client.Interface.DNS = []string{"10.9.0.99", testnet.ServerIP}
	h := newHarnessFor(t, p)
	fetchHello(t, h)
	if p.DNSUDP.Load() != 1 {
		t.Fatalf("working DNS received %d queries", p.DNSUDP.Load())
	}
}

func TestProductionStatusInterval(t *testing.T) {
	if testing.Short() {
		t.Skip("uses production timer")
	}
	h := newHarnessWithInterval(t, testnet.NewPair(t), StatusInterval)
	waitFor := func(timeout time.Duration, wantBusy bool) status.Status {
		t.Helper()
		deadline := time.Now().Add(timeout)
		for time.Now().Before(deadline) {
			st, _ := readStatus(t, h.statusPath)
			if st.Up && st.LastHandshakeUnix > 0 && (st.TCPConns > 0) == wantBusy {
				return st
			}
			time.Sleep(50 * time.Millisecond)
		}
		t.Fatalf("missing status busy=%t", wantBusy)
		return status.Status{}
	}
	// The handshake may precede the first connection. Verify its event separately,
	// then allow the next production tick to publish the connection count.
	waitFor(3*time.Second, false)
	c, rep, err := testnet.SocksConnect(h.socks, testnet.ServerIP, 7)
	if err != nil || rep != 0 {
		t.Fatalf("connect %d %v", rep, err)
	}
	defer c.Close()
	waitFor(StatusInterval+2*time.Second, true)
	c.Close()
	idle := waitFor(StatusInterval+2*time.Second, false)
	time.Sleep(StatusInterval + time.Second)
	st, _ := readStatus(t, h.statusPath)
	if st.UpdatedUnix != idle.UpdatedUnix {
		t.Fatal("idle status rewritten before idle IPC interval")
	}
}

func TestThroughputPair(t *testing.T) {
	p := testnet.NewThroughputPair(t)
	o := p.Client.Obfuscation
	if o.S4 == 0 || o.S1 != o.S4 || o.S2 != o.S4 || o.S3 != o.S4 {
		t.Fatal("throughput fixture needs a common message type offset")
	}
	if !o.RandomTrailers || o.HeaderProtectionKey == "" || o.ContentPaddingAddition == "" ||
		!strings.Contains(o.H1, "-") || !strings.Contains(o.H4, "-") {
		t.Fatal("throughput fixture must retain full AWG framing")
	}
	h := newHarnessFor(t, p)
	c, rep, err := testnet.SocksConnect(h.socks, testnet.ServerIP, 80)
	if err != nil || rep != 0 {
		t.Fatalf("connect: %d %v", rep, err)
	}
	defer c.Close()
	if err := c.SetDeadline(time.Now().Add(25 * time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(c, "GET /bulk HTTP/1.1\r\nHost: bulk\r\nConnection: close\r\n\r\n"); err != nil {
		t.Fatal(err)
	}
	resp, err := http.ReadResponse(bufio.NewReader(c), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK || resp.ContentLength != testnet.BulkBytes {
		t.Fatalf("unexpected bulk response: %d, %d bytes", resp.StatusCode, resp.ContentLength)
	}
	want := bytes.Repeat([]byte("nukero"), 8192)
	got := make([]byte, len(want))
	for offset := 0; offset < testnet.BulkBytes; offset += len(got) {
		n := min(len(got), testnet.BulkBytes-offset)
		if _, err := io.ReadFull(resp.Body, got[:n]); err != nil || !bytes.Equal(got[:n], want[:n]) {
			t.Fatalf("bulk mismatch at offset %d: %v", offset, err)
		}
	}
}
