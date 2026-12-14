package daemon

import (
	"context"
	"encoding/binary"
	"io"
	"net"
	"strconv"
	"strings"
	"testing"
	"time"

	"vpnguard.local/awg/internal/config"
	"vpnguard.local/awg/internal/testnet"
)

// A plain WireGuard profile (every obfuscation field empty) must carry traffic
// to a peer that has no obfuscation either.
func TestPlainWireGuardEndToEnd(t *testing.T) {
	h := newHarnessFor(t, testnet.NewPlainPair(t))
	c, rep, err := testnet.SocksConnect(h.socks, testnet.ServerIP, 80)
	if err != nil || rep != 0 {
		t.Fatalf("connect: rep=%d err=%v", rep, err)
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(10 * time.Second))
	_, _ = io.WriteString(c, "GET / HTTP/1.1\r\nHost: plain\r\nConnection: close\r\n\r\n")
	body, _ := io.ReadAll(c)
	if !strings.Contains(string(body), "hello from plain") {
		t.Fatalf("unexpected body %q", body)
	}
}

// On the wire the first packet of a plain profile is a standard WireGuard
// handshake initiation: exactly 148 bytes, message type 1, three zero bytes,
// and no junk packets before it.
func TestPlainWireGuardSendsStandardHandshake(t *testing.T) {
	pc, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer pc.Close()

	pair := testnet.NewPlainPair(t)
	cfg := *pair.Client
	cfg.Peer.Endpoint = "127.0.0.1:" + strconv.Itoa(pc.LocalAddr().(*net.UDPAddr).Port)
	v, err := config.Validate(&cfg)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- Run(ctx, v, Options{StatusInterval: time.Second, ErrorLog: func(string, ...any) {}}) }()
	defer func() {
		cancel()
		select {
		case <-done:
		case <-time.After(3 * time.Second):
			t.Error("daemon did not stop")
		}
	}()

	// Traffic towards the peer triggers the handshake.
	go func() {
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			c, _, err := testnet.SocksConnect(cfg.Listen.Socks, testnet.ServerIP, 80)
			if c != nil {
				c.Close()
			}
			if err == nil {
				return
			}
			time.Sleep(100 * time.Millisecond)
		}
	}()

	buf := make([]byte, 2048)
	_ = pc.SetReadDeadline(time.Now().Add(10 * time.Second))
	n, _, err := pc.ReadFrom(buf)
	if err != nil {
		t.Fatalf("no handshake packet: %v", err)
	}
	if n != 148 {
		t.Fatalf("first packet is %d bytes, want a 148-byte WireGuard initiation", n)
	}
	if typ := binary.LittleEndian.Uint32(buf[:4]); typ != 1 {
		t.Fatalf("message type %d, want 1 (handshake initiation)", typ)
	}
}
