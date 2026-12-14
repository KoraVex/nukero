package config

import (
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"
)

// Synthetic, test-only keys (32 bytes each, never used anywhere real).
var (
	testPriv = base64.StdEncoding.EncodeToString(seq(0x10))
	testPub  = base64.StdEncoding.EncodeToString(seq(0x40))
	testPSK  = base64.StdEncoding.EncodeToString(seq(0x70))
	testHPK  = base64.StdEncoding.EncodeToString(seq(0xa0))
)

func seq(start byte) []byte {
	b := make([]byte, 32)
	for i := range b {
		b[i] = start + byte(i)
	}
	return b
}

func validConfig() *Config {
	return &Config{
		Version: 1,
		Interface: Interface{
			PrivateKey: testPriv,
			Addresses:  []string{"10.8.0.2/32"},
			MTU:        1280,
			DNS:        []string{"1.1.1.1"},
		},
		Peer: Peer{
			PublicKey:           testPub,
			PresharedKey:        testPSK,
			Endpoint:            "203.0.113.10:443",
			AllowedIPs:          []string{"0.0.0.0/0"},
			PersistentKeepalive: "25",
		},
		Obfuscation: Obfuscation{
			Jc: 4, Jmin: 40, Jmax: 70, S1: 36, S2: 40, S3: 44, S4: 32,
			H1: "100000-200000", H2: "300000-400000", H3: "500000-600000", H4: "700000-800000",
			I1:                     "<b 0xc700000001><r 16><t>",
			HeaderProtectionKey:    testHPK,
			ContentPaddingAddition: "0-16",
			RandomTrailers:         true,
			DisableCookies:         true,
			RekeyAfterTime:         "110-130",
		},
		Listen:     Listen{Socks: "127.0.0.1:18088", HTTP: "127.0.0.1:18089"},
		StatusPath: "/var/db/vpnguard/awg/status.json",
	}
}

func toHex(b []byte) string {
	const h = "0123456789abcdef"
	out := make([]byte, 0, len(b)*2)
	for _, c := range b {
		out = append(out, h[c>>4], h[c&15])
	}
	return string(out)
}

func TestUAPIGolden(t *testing.T) {
	v, err := Validate(validConfig())
	if err != nil {
		t.Fatalf("Validate: %v", err)
	}
	want := strings.Join([]string{
		"private_key=" + toHex(seq(0x10)),
		"jc=4", "jmin=40", "jmax=70", "s1=36", "s2=40", "s3=44", "s4=32",
		"h1=100000-200000", "h2=300000-400000", "h3=500000-600000", "h4=700000-800000",
		"i1=<b 0xc700000001><r 16><t>",
		"header_protection_key=" + toHex(seq(0xa0)),
		"content_padding_addition=0-16",
		"rekey_after_time=110-130",
		"random_trailers=true",
		"disable_cookies=true",
		"public_key=" + toHex(seq(0x40)),
		"preshared_key=" + toHex(seq(0x70)),
		"endpoint=203.0.113.10:443",
		"persistent_keepalive_interval=25",
		"replace_allowed_ips=true",
		"allowed_ip=0.0.0.0/0",
	}, "\n") + "\n"
	if got := v.UAPI(UAPIOptions{}); got != want {
		t.Fatalf("UAPI mismatch\n got:\n%s\nwant:\n%s", got, want)
	}
	if got := v.UAPI(UAPIOptions{ListenPort: 51820, ForceKeepalive: "5"}); !strings.Contains(got, "listen_port=51820\n") || !strings.Contains(got, "persistent_keepalive_interval=5\n") {
		t.Fatalf("options not applied:\n%s", got)
	}
}

func TestUAPIOmitsUnset(t *testing.T) {
	c := validConfig()
	c.Obfuscation = Obfuscation{}
	c.Peer.PresharedKey = ""
	c.Peer.PersistentKeepalive = ""
	v, err := Validate(c)
	if err != nil {
		t.Fatal(err)
	}
	got := v.UAPI(UAPIOptions{})
	for _, k := range []string{"jc=", "h1=", "i1=", "header_protection_key=", "preshared_key=", "random_trailers", "persistent_keepalive_interval"} {
		if strings.Contains(got, k) {
			t.Errorf("unset key %q rendered:\n%s", k, got)
		}
	}
}

func TestValidateRejects(t *testing.T) {
	cases := []struct {
		name   string
		mutate func(c *Config)
		want   string
	}{
		{"version", func(c *Config) { c.Version = 2 }, "version"},
		{"missing private key", func(c *Config) { c.Interface.PrivateKey = "" }, "interface.privateKey"},
		{"short key", func(c *Config) { c.Interface.PrivateKey = base64.StdEncoding.EncodeToString([]byte("short")) }, "interface.privateKey"},
		{"hex key", func(c *Config) { c.Peer.PublicKey = toHex(seq(1)) }, "peer.publicKey"},
		{"bad psk", func(c *Config) { c.Peer.PresharedKey = "!!" }, "peer.presharedKey"},
		{"ipv6 address", func(c *Config) { c.Interface.Addresses = []string{"fd00::2/128"} }, "interface.addresses"},
		{"non-/32 address", func(c *Config) { c.Interface.Addresses = []string{"10.0.0.2/24"} }, "interface.addresses"},
		{"no address", func(c *Config) { c.Interface.Addresses = nil }, "interface.addresses"},
		{"mtu low", func(c *Config) { c.Interface.MTU = 100 }, "interface.mtu"},
		{"mtu high", func(c *Config) { c.Interface.MTU = 9000 }, "interface.mtu"},
		{"no dns", func(c *Config) { c.Interface.DNS = nil }, "interface.dns"},
		{"ipv6 dns", func(c *Config) { c.Interface.DNS = []string{"2606:4700::1111"} }, "interface.dns"},
		{"ipv6 endpoint", func(c *Config) { c.Peer.Endpoint = "[2001:db8::1]:443" }, "peer.endpoint"},
		{"name endpoint", func(c *Config) { c.Peer.Endpoint = "vpn.example.com:443" }, "peer.endpoint"},
		{"port zero", func(c *Config) { c.Peer.Endpoint = "203.0.113.10:0" }, "peer.endpoint"},
		{"no port", func(c *Config) { c.Peer.Endpoint = "203.0.113.10" }, "peer.endpoint"},
		{"partial tunnel", func(c *Config) { c.Peer.AllowedIPs = []string{"10.0.0.0/8"} }, "0.0.0.0/0"},
		{"ipv6 allowed", func(c *Config) { c.Peer.AllowedIPs = []string{"0.0.0.0/0", "::/0"} }, "peer.allowedIPs"},
		{"non-canonical prefix", func(c *Config) { c.Peer.AllowedIPs = []string{"0.0.0.0/0", "10.0.0.1/8"} }, "peer.allowedIPs"},
		{"keepalive text", func(c *Config) { c.Peer.PersistentKeepalive = "often" }, "peer.persistentKeepalive"},
		{"keepalive huge", func(c *Config) { c.Peer.PersistentKeepalive = "70000" }, "peer.persistentKeepalive"},
		{"jc", func(c *Config) { c.Obfuscation.Jc = 500 }, "obfuscation.jc"},
		{"jmin>jmax", func(c *Config) { c.Obfuscation.Jmin = 80 }, "obfuscation.jmin"},
		{"jmax", func(c *Config) { c.Obfuscation.Jmax = 5000 }, "obfuscation.jmax"},
		{"s1", func(c *Config) { c.Obfuscation.S1 = 70000 }, "obfuscation.s1"},
		{"h1 format", func(c *Config) { c.Obfuscation.H1 = "1-2-3" }, "obfuscation.h1"},
		{"h2 reversed", func(c *Config) { c.Obfuscation.H2 = "9-1" }, "obfuscation.h2"},
		{"h3 injection", func(c *Config) { c.Obfuscation.H3 = "1\nprivate_key=00" }, "obfuscation.h3"},
		{"i1 newline", func(c *Config) { c.Obfuscation.I1 = "<b 0x01>\nlisten_port=1" }, "obfuscation.i1"},
		{"i2 not a chain", func(c *Config) { c.Obfuscation.I2 = "hello" }, "obfuscation.i2"},
		{"i3 too long", func(c *Config) { c.Obfuscation.I3 = "<b 0x" + strings.Repeat("ab", maxChainLen) + ">" }, "obfuscation.i3"},
		{"hpk", func(c *Config) { c.Obfuscation.HeaderProtectionKey = "AAAA" }, "obfuscation.headerProtectionKey"},
		{"cpa", func(c *Config) { c.Obfuscation.ContentPaddingAddition = "-5" }, "obfuscation.contentPaddingAddition"},
		{"public socks", func(c *Config) { c.Listen.Socks = "0.0.0.0:18088" }, "listen.socks"},
		{"lan http", func(c *Config) { c.Listen.HTTP = "192.168.1.2:18089" }, "listen.http"},
		{"localhost alias", func(c *Config) { c.Listen.HTTP = "127.0.0.2:18089" }, "listen.http"},
		{"ipv6 loopback", func(c *Config) { c.Listen.Socks = "[::1]:18088" }, "listen.socks"},
		{"same port", func(c *Config) { c.Listen.HTTP = c.Listen.Socks }, "different ports"},
		{"relative status", func(c *Config) { c.StatusPath = "status.json" }, "statusPath"},
		{"unclean status", func(c *Config) { c.StatusPath = "/var/db/../tmp/x" }, "statusPath"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := validConfig()
			tc.mutate(c)
			_, err := Validate(c)
			if err == nil {
				t.Fatal("expected an error")
			}
			if !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("error %q does not mention %q", err, tc.want)
			}
			assertNoSecrets(t, err.Error())
		})
	}
}

func assertNoSecrets(t *testing.T, s string) {
	t.Helper()
	for _, secret := range []string{testPriv, testPub, testPSK, testHPK, toHex(seq(0x10)), toHex(seq(0x70)), toHex(seq(0xa0))} {
		if strings.Contains(s, secret) {
			t.Fatalf("message leaks key material: %q", s)
		}
	}
}

func TestParseStrict(t *testing.T) {
	good, _ := json.Marshal(validConfig())
	if _, err := Parse(strings.NewReader(string(good))); err != nil {
		t.Fatalf("valid document rejected: %v", err)
	}
	unknown := strings.Replace(string(good), `"version":1`, `"version":1,"postUp":"rm -rf /"`, 1)
	if _, err := Parse(strings.NewReader(unknown)); err == nil || !strings.Contains(err.Error(), "unknown field") {
		t.Fatalf("unknown field accepted: %v", err)
	}
	if _, err := Parse(strings.NewReader(string(good) + "{}")); err == nil {
		t.Fatal("trailing document accepted")
	}
	if _, err := Parse(strings.NewReader(strings.Repeat(" ", MaxConfigBytes+1))); err == nil {
		t.Fatal("oversized document accepted")
	}
	wrongType := strings.Replace(string(good), `"mtu":1280`, `"mtu":"`+testPriv+`"`, 1)
	_, err := Parse(strings.NewReader(wrongType))
	if err == nil {
		t.Fatal("wrong type accepted")
	}
	assertNoSecrets(t, err.Error())
	// null optional fields decode as unset.
	nulls := strings.Replace(string(good), `"rekeyTimeout":""`, `"rekeyTimeout":null`, 1)
	if _, err := Parse(strings.NewReader(nulls)); err != nil {
		t.Fatalf("null optional rejected: %v", err)
	}
}
