//go:build darwin

package roam

import (
	"strings"
	"syscall"

	"golang.org/x/net/route"
)

const (
	rtmAdd     = syscall.RTM_ADD
	rtmDelete  = syscall.RTM_DELETE
	rtmChange  = syscall.RTM_CHANGE
	rtmNewAddr = syscall.RTM_NEWADDR
	rtmDelAddr = syscall.RTM_DELADDR

	rtaxDst     = syscall.RTAX_DST
	rtaxNetmask = syscall.RTAX_NETMASK
	rtaxIFA     = syscall.RTAX_IFA
)

// virtualPrefixes are interfaces whose changes never move the engine's
// socket: our own and other tunnels, loopback and IPv6 transition devices.
var virtualPrefixes = []string{"utun", "lo", "ipsec", "gif", "stf"}

func physical(name string) bool {
	if name == "" {
		return true // vanished or unknown: count it, a missed switch costs more than one extra rebind
	}
	for _, p := range virtualPrefixes {
		if strings.HasPrefix(name, p) {
			return false
		}
	}
	return true
}

func isIPv4Zero(a route.Addr) bool {
	v4, ok := a.(*route.Inet4Addr)
	return ok && v4.IP == [4]byte{}
}

func addrAt(addrs []route.Addr, i int) route.Addr {
	if i < len(addrs) {
		return addrs[i]
	}
	return nil
}

// Relevant reports whether a route-socket message can change which network
// the engine's IPv4 socket must use: an IPv4 address added to or removed from
// a physical interface, or the IPv4 default route changing on one. ARP/NDP
// neighbour entries, IPv6 address rotation and tunnel routes (sing-box's
// utun99 split routes included) are ignored. ifName maps an index to a name.
func Relevant(msg route.Message, ifName func(int) string) bool {
	switch m := msg.(type) {
	case *route.InterfaceAddrMessage:
		if m.Type != rtmNewAddr && m.Type != rtmDelAddr {
			return false
		}
		if _, ok := addrAt(m.Addrs, rtaxIFA).(*route.Inet4Addr); !ok {
			return false
		}
		return physical(ifName(m.Index))
	case *route.RouteMessage:
		if m.Type != rtmAdd && m.Type != rtmDelete && m.Type != rtmChange {
			return false
		}
		if !isIPv4Zero(addrAt(m.Addrs, rtaxDst)) {
			return false
		}
		if mask := addrAt(m.Addrs, rtaxNetmask); mask != nil && !isIPv4Zero(mask) {
			return false
		}
		return physical(ifName(m.Index))
	}
	return false
}

// relevantBatch parses one read from the route socket. A batch that does not
// parse counts as relevant (conservative: one extra rebind is cheap).
func relevantBatch(b []byte, ifName func(int) string) bool {
	msgs, err := route.ParseRIB(route.RIBTypeRoute, b)
	if err != nil {
		return true
	}
	for _, m := range msgs {
		if Relevant(m, ifName) {
			return true
		}
	}
	return false
}
