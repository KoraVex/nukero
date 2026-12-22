package bind

import (
	"errors"
	"net"
	"strconv"
	"testing"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
)

func TestUDPBindOpenCloseRebind(t *testing.T) {
	b := NewDefault()
	fns, port1, err := b.Open(0)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	if port1 == 0 || len(fns) != 1 {
		t.Fatalf("unexpected open result: port=%d fns=%d", port1, len(fns))
	}
	if _, _, err := b.Open(0); !errors.Is(err, conn.ErrBindAlreadyOpen) {
		t.Fatalf("second Open: got %v, want ErrBindAlreadyOpen", err)
	}

	b2 := NewDefault()
	fns2, port2, err := b2.Open(0)
	if err != nil {
		t.Fatalf("Open b2: %v", err)
	}
	defer b2.Close()

	ep2, err := b.ParseEndpoint("127.0.0.1:" + strconv.Itoa(int(port2)))
	if err != nil {
		t.Fatalf("ParseEndpoint: %v", err)
	}
	payload := []byte("hello-awg-bind")
	if err := b.Send([][]byte{payload}, ep2); err != nil {
		t.Fatalf("Send: %v", err)
	}

	buf := make([]byte, 2048)
	sizes := []int{0}
	eps := make([]conn.Endpoint, 1)
	n, err := fns2[0]([][]byte{buf}, sizes, eps)
	if err != nil || n != 1 {
		t.Fatalf("Receive: n=%d err=%v", n, err)
	}
	if string(buf[:sizes[0]]) != string(payload) {
		t.Fatalf("payload mismatch: got %q, want %q", buf[:sizes[0]], payload)
	}

	// Verify Close causes ReceiveFunc to return net.ErrClosed cleanly.
	if err := b.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
	if _, err := fns[0]([][]byte{buf}, sizes, eps); !errors.Is(err, net.ErrClosed) {
		t.Fatalf("Receive after Close: got %v, want net.ErrClosed", err)
	}

	// Rebind on a new port works cleanly.
	if _, _, err := b.Open(0); err != nil {
		t.Fatalf("Reopen: %v", err)
	}
	_ = b.Close()
}

func BenchmarkUDPBindSendReceive(b *testing.B) {
	b1 := NewDefault()
	fns1, port1, err := b1.Open(0)
	if err != nil {
		b.Fatal(err)
	}
	defer b1.Close()

	b2 := NewDefault()
	fns2, port2, err := b2.Open(0)
	if err != nil {
		b.Fatal(err)
	}
	defer b2.Close()

	ep2, err := b1.ParseEndpoint("127.0.0.1:" + strconv.Itoa(int(port2)))
	if err != nil {
		b.Fatal(err)
	}
	_ = fns1
	_ = port1

	sendBufs := [][]byte{make([]byte, 1280)}
	recvBufs := [][]byte{make([]byte, 2048)}
	sizes := []int{0}
	eps := make([]conn.Endpoint, 1)

	// Warm up lastAddr/lastEP cache.
	if err := b1.Send(sendBufs, ep2); err != nil {
		b.Fatal(err)
	}
	if _, err := fns2[0](recvBufs, sizes, eps); err != nil {
		b.Fatal(err)
	}

	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if err := b1.Send(sendBufs, ep2); err != nil {
			b.Fatal(err)
		}
		if _, err := fns2[0](recvBufs, sizes, eps); err != nil {
			b.Fatal(err)
		}
	}
}
