package testnet

import (
	"bytes"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
	"github.com/amnezia-vpn/amneziawg-go/v3/device"
	"github.com/amnezia-vpn/amneziawg-go/v3/tun/netstack"
	"golang.org/x/net/dns/dnsmessage"

	"vpnguard.local/awg/internal/config"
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
	Client  *config.Config
	Secrets []string // every key in base64 and hex, for leak checks
	Server  *device.Device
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
func NewPair(t testing.TB) *Pair { return newPair(t, false) }

// NewPlainPair starts a server peer that speaks standard WireGuard: no obfuscation
// field is set on either side, as in a plain wg-quick client config.
func NewPlainPair(t testing.TB) *Pair { return newPair(t, true) }

func newPair(t testing.TB, plain bool) *Pair {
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
	if plain {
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
	startServices(t, snet)
	p := &Pair{Client: cfg, Server: sdev}
	for _, k := range [][]byte{cli.Priv, psk, hpk, srv.Priv} {
		p.Secrets = append(p.Secrets, b64(k), hex.EncodeToString(k))
	}
	return p
}

func startServices(t testing.TB, snet *netstack.Net) {
	t.Helper()
	// HTTP: /bulk streams BulkBytes, everything else answers "hello".
	hl, err := snet.ListenTCP(&net.TCPAddr{Port: 80})
	if err != nil {
		t.Fatal(err)
	}
	chunk := bytes.Repeat([]byte("vpnguard"), 8192)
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
			if reply := answerDNS(buf[:n]); reply != nil {
				_, _ = dns.WriteTo(reply, src)
			}
		}
	}()
}

func answerDNS(q []byte) []byte {
	var p dnsmessage.Parser
	hdr, err := p.Start(q)
	if err != nil {
		return nil
	}
	question, err := p.Question()
	if err != nil {
		return nil
	}
	b := dnsmessage.NewBuilder(nil, dnsmessage.Header{ID: hdr.ID, Response: true, Authoritative: true, RecursionDesired: hdr.RecursionDesired})
	b.EnableCompression()
	_ = b.StartQuestions()
	_ = b.Question(question)
	_ = b.StartAnswers()
	if question.Type == dnsmessage.TypeA && strings.EqualFold(question.Name.String(), TestDomain+".") {
		_ = b.AResource(dnsmessage.ResourceHeader{Name: question.Name, Class: dnsmessage.ClassINET, TTL: 60},
			dnsmessage.AResource{A: netip.MustParseAddr(ServerIP).As4()})
	}
	out, err := b.Finish()
	if err != nil {
		return nil
	}
	return out
}
