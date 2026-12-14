//go:build darwin

package roam

import (
	"context"
	"syscall"
	"testing"
	"time"

	"golang.org/x/net/route"
)

var names = map[int]string{1: "lo0", 4: "en0", 7: "en7", 20: "utun99", 21: "utun4"}

func nameOf(i int) string { return names[i] }

func addrs(slot int, a route.Addr) []route.Addr {
	out := make([]route.Addr, syscall.RTAX_MAX)
	out[slot] = a
	return out
}

func v4(a, b, c, d byte) *route.Inet4Addr { return &route.Inet4Addr{IP: [4]byte{a, b, c, d}} }

func TestRelevantMessages(t *testing.T) {
	defaultRoute := func(typ, index int) *route.RouteMessage {
		as := addrs(syscall.RTAX_DST, v4(0, 0, 0, 0))
		as[syscall.RTAX_NETMASK] = v4(0, 0, 0, 0)
		as[syscall.RTAX_GATEWAY] = v4(192, 0, 2, 1)
		return &route.RouteMessage{Type: typ, Index: index, Addrs: as}
	}
	hostRoute := &route.RouteMessage{Type: syscall.RTM_ADD, Index: 4, Addrs: addrs(syscall.RTAX_DST, v4(192, 0, 2, 77))}
	splitRoute := func() *route.RouteMessage {
		as := addrs(syscall.RTAX_DST, v4(0, 0, 0, 0))
		as[syscall.RTAX_NETMASK] = v4(128, 0, 0, 0) // sing-box 0.0.0.0/1 on utun
		return &route.RouteMessage{Type: syscall.RTM_ADD, Index: 4, Addrs: as}
	}()
	cases := []struct {
		name string
		msg  route.Message
		want bool
	}{
		{"new IPv4 address on Wi-Fi", &route.InterfaceAddrMessage{Type: syscall.RTM_NEWADDR, Index: 4, Addrs: addrs(syscall.RTAX_IFA, v4(172, 20, 10, 2))}, true},
		{"IPv4 address removed on Ethernet", &route.InterfaceAddrMessage{Type: syscall.RTM_DELADDR, Index: 7, Addrs: addrs(syscall.RTAX_IFA, v4(192, 0, 2, 5))}, true},
		{"IPv4 address on vanished interface", &route.InterfaceAddrMessage{Type: syscall.RTM_DELADDR, Index: 99, Addrs: addrs(syscall.RTAX_IFA, v4(192, 0, 2, 5))}, true},
		{"IPv6 privacy address rotation", &route.InterfaceAddrMessage{Type: syscall.RTM_NEWADDR, Index: 4, Addrs: addrs(syscall.RTAX_IFA, &route.Inet6Addr{IP: [16]byte{0x20, 0x01, 0x0d, 0xb8}})}, false},
		{"address on sing-box utun99", &route.InterfaceAddrMessage{Type: syscall.RTM_NEWADDR, Index: 20, Addrs: addrs(syscall.RTAX_IFA, v4(172, 19, 0, 1))}, false},
		{"address on loopback", &route.InterfaceAddrMessage{Type: syscall.RTM_NEWADDR, Index: 1, Addrs: addrs(syscall.RTAX_IFA, v4(127, 0, 0, 1))}, false},
		{"default route added on Wi-Fi", defaultRoute(syscall.RTM_ADD, 4), true},
		{"default route deleted", defaultRoute(syscall.RTM_DELETE, 4), true},
		{"default route changed", defaultRoute(syscall.RTM_CHANGE, 7), true},
		{"default route on another tunnel", defaultRoute(syscall.RTM_ADD, 21), false},
		{"ARP neighbour entry", hostRoute, false},
		{"sing-box split route", splitRoute, false},
		{"route lookup reply", defaultRoute(syscall.RTM_GET, 4), false},
	}
	for _, c := range cases {
		if got := Relevant(c.msg, nameOf); got != c.want {
			t.Errorf("%s: Relevant = %v, want %v", c.name, got, c.want)
		}
	}
}

func TestUnparsableBatchCountsAsRelevant(t *testing.T) {
	if !relevantBatch([]byte{0x10, 0x00, 0xff, 0x01, 0, 0, 0, 0}, nameOf) {
		t.Fatal("a batch that does not parse must trigger (conservative)")
	}
}

func TestMarshalledDefaultRouteRoundTrips(t *testing.T) {
	// A real wire-format message through the same parser the watcher uses.
	m := &route.RouteMessage{
		Version: syscall.RTM_VERSION, Type: syscall.RTM_ADD, Index: 4, ID: 1, Seq: 1,
		Addrs: []route.Addr{v4(0, 0, 0, 0), v4(192, 0, 2, 1), v4(0, 0, 0, 0)},
	}
	b, err := m.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	if !relevantBatch(b, nameOf) {
		t.Fatal("marshalled default-route add must be relevant")
	}
}

func TestWatchOpensWithoutPrivilegesAndStops(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	ch, err := Watch(ctx)
	if err != nil {
		t.Fatalf("route socket must open unprivileged: %v", err)
	}
	cancel()
	deadline := time.After(3 * time.Second)
	for {
		select {
		case _, ok := <-ch:
			if !ok {
				return
			}
		case <-deadline:
			t.Fatal("watcher did not stop after cancel")
		}
	}
}
