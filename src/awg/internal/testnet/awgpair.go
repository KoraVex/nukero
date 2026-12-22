package testnet

import (
	"bytes"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
	"github.com/amnezia-vpn/amneziawg-go/v3/device"
	"github.com/amnezia-vpn/amneziawg-go/v3/tun/netstack"
	"golang.org/x/net/dns/dnsmessage"

	"nukero.local/awg/internal/config"
)

// Addresses and sizes of the synthetic AmneziaWG server.
const (
	ServerIP   = "10.9.0.1"
	ClientIP   = "10.9.0.2"
	TestDomain = "files.example.com"
)

// Pair is a running "server" AmneziaWG peer on its own netstack (HTTP on
// :80 with /bulk, TCP and UDP echo on :7, DNS on :53) and a matching client
// configuration whose listeners are free loopback ports.
type Pair struct {
	Client         *config.Config
	Secrets        []string // every key in base64 and hex, for leak checks
	Server         *device.Device
	DNSUDP, DNSTCP atomic.Int64
}

// KeyPair is a Curve25519 key pair.
type KeyPair struct{ Priv, Pub []byte }

func NewKeyPair(t testing.TB) KeyPair {
	k, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return KeyPair{k.Bytes(), k.PublicKey().Bytes()}
}

func random32(t testing.TB) []byte {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		t.Fatal(err)
	}
	return b
}

// FreePort returns a currently free loopback port.
func FreePort(t testing.TB, network string) uint16 {
	t.Helper()
	switch network {
	case "udp":
		pc, err := net.ListenPacket("udp4", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		defer pc.Close()
		return uint16(pc.LocalAddr().(*net.UDPAddr).Port)
	default:
		ln, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		defer ln.Close()
		return uint16(ln.Addr().(*net.TCPAddr).Port)
	}
}

// NewPair starts an AmneziaWG 3.1 server peer (full obfuscation); it is closed by t.Cleanup.
func NewPair(t testing.TB) *Pair { return newPair(t, mixedOffsets) }

// NewPlainPair starts a server peer that speaks standard WireGuard: no obfuscation
// field is set on either side, as in a plain wg-quick client config.
func NewPlainPair(t testing.TB) *Pair { return newPair(t, plainWG) }

// NewThroughputPair keeps AWG padding, random trailers and header ranges.
// With mixed offsets, a bulk frame can match a control type at another
// offset before the receiver checks its transport type. Read all four
// disjoint ranges at the same offset for repeatable throughput measurements.
func NewThroughputPair(t testing.TB) *Pair { return newPair(t, alignedOffsets) }

type pairProfile uint8

const (
	mixedOffsets pairProfile = iota
	alignedOffsets
	plainWG
)

func newPair(t testing.TB, profile pairProfile) *Pair {
	t.Helper()
	srv, cli := NewKeyPair(t), NewKeyPair(t)
	psk, hpk := random32(t), random32(t)
	b64 := base64.StdEncoding.EncodeToString
	serverPort := FreePort(t, "udp")

	cfg := &config.Config{
		Version: 1,
		Interface: config.Interface{
			PrivateKey: b64(cli.Priv), Addresses: []string{ClientIP + "/32"}, MTU: 1280, DNS: []string{ServerIP},
		},
		Peer: config.Peer{
			PublicKey: b64(srv.Pub), PresharedKey: b64(psk),
			Endpoint:   "127.0.0.1:" + strconv.Itoa(int(serverPort)),
			AllowedIPs: []string{"0.0.0.0/0"}, PersistentKeepalive: "25",
		},
		Obfuscation: config.Obfuscation{
			Jc: 4, Jmin: 40, Jmax: 70, S1: 36, S2: 40, S3: 44, S4: 32,
			H1: "100000-200000", H2: "300000-400000", H3: "500000-600000", H4: "700000-800000",
			I1:                     "<b 0xc70000000108><r 16><t>",
			HeaderProtectionKey:    b64(hpk),
			ContentPaddingAddition: "0-16",
			RandomTrailers:         true,
			DisableCookies:         true,
		},
		Listen: config.Listen{
			Socks: "127.0.0.1:" + strconv.Itoa(int(FreePort(t, "tcp"))),
			HTTP:  "127.0.0.1:" + strconv.Itoa(int(FreePort(t, "tcp"))),
		},
		StatusPath: filepath.Join(t.TempDir(), "status.json"),
	}
	switch profile {
	case alignedOffsets:
		o := &cfg.Obfuscation
		o.S1, o.S2, o.S3 = o.S4, o.S4, o.S4
	case plainWG:
		cfg.Obfuscation = config.Obfuscation{}
	}
	v, err := config.Validate(cfg)
	if err != nil {
		t.Fatal(err)
	}
	// Server: same obfuscation (device-level lines of the client UAPI).
	var obf strings.Builder
	for _, line := range strings.Split(v.UAPI(config.UAPIOptions{}), "\n") {
		if strings.HasPrefix(line, "public_key=") {
			break
		}
		if line != "" && !strings.HasPrefix(line, "private_key=") {
			obf.WriteString(line + "\n")
		}
	}
	stun, snet, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr(ServerIP)}, nil, 1280)
	if err != nil {
		t.Fatal(err)
	}
	sdev := device.NewDevice(stun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelSilent, ""))
	uapi := fmt.Sprintf("private_key=%s\nlisten_port=%d\n%spublic_key=%s\npreshared_key=%s\nallowed_ip=%s/32\n",
		hex.EncodeToString(srv.Priv), serverPort, obf.String(), hex.EncodeToString(cli.Pub), hex.EncodeToString(psk), ClientIP)
	if err := sdev.IpcSet(uapi); err != nil {
		t.Fatal(err)
	}
	if err := sdev.Up(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(sdev.Close)
	p := &Pair{Client: cfg, Server: sdev}
	startServices(t, snet, p)
	for _, k := range [][]byte{cli.Priv, psk, hpk, srv.Priv} {
		p.Secrets = append(p.Secrets, b64(k), hex.EncodeToString(k))
	}
	return p
}

func startServices(t testing.TB, snet *netstack.Net, pair *Pair) {
	t.Helper()
	// HTTP: /bulk streams BulkBytes, everything else answers "hello".
	hl, err := snet.ListenTCP(&net.TCPAddr{Port: 80})
	if err != nil {
		t.Fatal(err)
	}
	chunk := bytes.Repeat([]byte("nukero"), 8192)
	go http.Serve(hl, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/bulk" {
			w.Header().Set("Content-Length", strconv.Itoa(BulkBytes))
			for n := BulkBytes; n > 0; n -= len(chunk) {
				if _, err := w.Write(chunk[:min(n, len(chunk))]); err != nil {
					return
				}
			}
			return
		}
		_, _ = io.WriteString(w, "hello from "+r.Host)
	}))
	// TCP echo on :7.
	el, err := snet.ListenTCP(&net.TCPAddr{Port: 7})
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		for {
			c, err := el.Accept()
			if err != nil {
				return
			}
			go func() { defer c.Close(); _, _ = io.Copy(c, c) }()
		}
	}()
	// UDP echo on :7.
	ue, err := snet.ListenUDP(&net.UDPAddr{Port: 7})
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		buf := make([]byte, 65535)
		for {
			n, src, err := ue.ReadFrom(buf)
			if err != nil {
				return
			}
			_, _ = ue.WriteTo(buf[:n], src)
		}
	}()
	// DNS on :53: TestDomain A -> ServerIP, NOERROR/empty for the rest.
	dns, err := snet.ListenUDP(&net.UDPAddr{Port: 53})
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		buf := make([]byte, 1500)
		for {
			n, src, err := dns.ReadFrom(buf)
			if err != nil {
				return
			}
			pair.DNSUDP.Add(1)
			if reply := answerDNS(buf[:n], false); reply != nil {
				_, _ = dns.WriteTo(reply, src)
			}
		}
	}()
	tcpDNS, err := snet.ListenTCP(&net.TCPAddr{Port: 53})
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		for {
			c, err := tcpDNS.Accept()
			if err != nil {
				return
			}
			func() {
				defer c.Close()
				_ = c.SetDeadline(time.Now().Add(2 * time.Second))
				var size uint16
				if binary.Read(c, binary.BigEndian, &size) != nil {
					return
				}
				query := make([]byte, size)
				if _, err := io.ReadFull(c, query); err != nil {
					return
				}
				pair.DNSTCP.Add(1)
				reply := answerDNS(query, true)
				_, _ = c.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(reply))), reply...))
			}()
		}
	}()
}

func answerDNS(q []byte, tcp bool) []byte {
	var p dnsmessage.Parser
	hdr, err := p.Start(q)
	if err != nil {
		return nil
	}
	question, err := p.Question()
	if err != nil {
		return nil
	}
	host := strings.ToLower(question.Name.String())
	alias := dnsmessage.MustNewName("target.example.com.")
	owner := question.Name
	switch host {
	case "silent.example.com.":
		return nil
	case "wrong-id.example.com.":
		hdr.ID++
	case "wrong-question.example.com.":
		question.Name = alias
	case "foreign.example.com.":
		owner = alias
	}
	truncated := host == "truncated.example.com." && !tcp
	b := dnsmessage.NewBuilder(nil, dnsmessage.Header{ID: hdr.ID, Response: true, Truncated: truncated, RecursionDesired: hdr.RecursionDesired})
	b.EnableCompression()
	_ = b.StartQuestions()
	_ = b.Question(question)
	_ = b.StartAnswers()
	if host == "alias.example.com." || host == "cycle.example.com." {
		if host == "cycle.example.com." {
			alias = question.Name
		}
		_ = b.CNAMEResource(dnsmessage.ResourceHeader{Name: owner, Class: dnsmessage.ClassINET}, dnsmessage.CNAMEResource{CNAME: alias})
		owner = alias
	}
	switch host {
	case TestDomain + ".", "wrong-id.example.com.", "wrong-question.example.com.", "foreign.example.com.", "alias.example.com.", "truncated.example.com.":
		if !truncated && question.Type == dnsmessage.TypeA {
			_ = b.AResource(dnsmessage.ResourceHeader{Name: owner, Class: dnsmessage.ClassINET, TTL: 60}, dnsmessage.AResource{A: netip.MustParseAddr(ServerIP).As4()})
		}
	}
	out, err := b.Finish()
	if err != nil {
		return nil
	}
	return out
}
