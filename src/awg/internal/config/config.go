// Package config loads and validates the vpnguard-awg daemon configuration
// (/usr/local/etc/vpnguard/awg.json, written by the Python backend) and turns
// it into the amneziawg-go UAPI text.
//
// Error messages never contain key material or obfuscation values: they name
// the offending field only.
package config

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
)

// MaxConfigBytes caps the size of a configuration document.
const MaxConfigBytes = 256 * 1024

// maxChainLen caps a single I1..I5 obfuscation chain specification.
const maxChainLen = 16 * 1024

// Config is the daemon configuration (schema version 1).
type Config struct {
	Version     int         `json:"version"`
	Interface   Interface   `json:"interface"`
	Peer        Peer        `json:"peer"`
	Obfuscation Obfuscation `json:"obfuscation"`
	Listen      Listen      `json:"listen"`
	StatusPath  string      `json:"statusPath"`
}

// Interface holds the local side of the tunnel.
type Interface struct {
	PrivateKey string   `json:"privateKey"`
	Addresses  []string `json:"addresses"`
	MTU        int      `json:"mtu"`
	DNS        []string `json:"dns"`
}

// Peer holds the remote server.
type Peer struct {
	PublicKey           string   `json:"publicKey"`
	PresharedKey        string   `json:"presharedKey"`
	Endpoint            string   `json:"endpoint"`
	AllowedIPs          []string `json:"allowedIPs"`
	PersistentKeepalive string   `json:"persistentKeepalive"`
}

// Obfuscation holds the AmneziaWG 1.x/2.x/3.1 parameters. Range-capable
// values are strings ("N" or "A-B"); an empty string means "not set".
type Obfuscation struct {
	Jc                     uint32 `json:"jc"`
	Jmin                   uint32 `json:"jmin"`
	Jmax                   uint32 `json:"jmax"`
	S1                     uint32 `json:"s1"`
	S2                     uint32 `json:"s2"`
	S3                     uint32 `json:"s3"`
	S4                     uint32 `json:"s4"`
	H1                     string `json:"h1"`
	H2                     string `json:"h2"`
	H3                     string `json:"h3"`
	H4                     string `json:"h4"`
	I1                     string `json:"i1"`
	I2                     string `json:"i2"`
	I3                     string `json:"i3"`
	I4                     string `json:"i4"`
	I5                     string `json:"i5"`
	HeaderProtectionKey    string `json:"headerProtectionKey"`
	ContentPaddingAddition string `json:"contentPaddingAddition"`
	RandomTrailers         bool   `json:"randomTrailers"`
	DisableCookies         bool   `json:"disableCookies"`
	RekeyAfterTime         string `json:"rekeyAfterTime"`
	RekeyTimeout           string `json:"rekeyTimeout"`
	RejectAfterTime        string `json:"rejectAfterTime"`
	KeepaliveTimeout       string `json:"keepaliveTimeout"`
	MaxHandshakeAttempts   string `json:"maxHandshakeAttempts"`
}

// Listen holds the local proxy listeners (loopback only).
type Listen struct {
	Socks string `json:"socks"`
	HTTP  string `json:"http"`
}

// Validated is a configuration that passed Validate, with parsed values.
type Validated struct {
	Raw        *Config
	Addresses  []netip.Addr
	DNS        []netip.Addr
	MTU        int
	Endpoint   netip.AddrPort
	SocksAddr  netip.AddrPort
	HTTPAddr   netip.AddrPort
	StatusPath string

	privateKeyHex   string
	publicKeyHex    string
	presharedKeyHex string
	headerKeyHex    string
	allowedIPs      []netip.Prefix
}

var rangeRe = regexp.MustCompile(`^[0-9]{1,10}(-[0-9]{1,10})?$`)

// Parse decodes a configuration document strictly (unknown fields, trailing
// data and oversized input are errors) and validates it.
func Parse(r io.Reader) (*Validated, error) {
	data, err := io.ReadAll(io.LimitReader(r, MaxConfigBytes+1))
	if err != nil {
		return nil, errors.New("config: read failed")
	}
	if len(data) > MaxConfigBytes {
		return nil, errors.New("config: document too large")
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	var cfg Config
	if err := dec.Decode(&cfg); err != nil {
		return nil, fmt.Errorf("config: invalid JSON: %s", sanitizeJSONError(err))
	}
	if dec.More() {
		return nil, errors.New("config: trailing data after JSON document")
	}
	var extra json.RawMessage
	if err := dec.Decode(&extra); err != io.EOF {
		return nil, errors.New("config: trailing data after JSON document")
	}
	return Validate(&cfg)
}

// sanitizeJSONError keeps the structural part of a decoding error and drops
// any value excerpt (a malformed key must never be echoed).
func sanitizeJSONError(err error) string {
	var typeErr *json.UnmarshalTypeError
	if errors.As(err, &typeErr) {
		return fmt.Sprintf("field %q has the wrong type", typeErr.Field)
	}
	var syntaxErr *json.SyntaxError
	if errors.As(err, &syntaxErr) {
		return fmt.Sprintf("syntax error at offset %d", syntaxErr.Offset)
	}
	msg := err.Error()
	if strings.HasPrefix(msg, "json: unknown field ") {
		return strings.TrimPrefix(msg, "json: ")
	}
	return "malformed document"
}

func fieldErr(field, reason string) error {
	return fmt.Errorf("config: %s: %s", field, reason)
}

func decodeKey(field, value string, optional bool) (string, error) {
	if value == "" {
		if optional {
			return "", nil
		}
		return "", fieldErr(field, "required")
	}
	raw, err := base64.StdEncoding.Strict().DecodeString(value)
	if err != nil || len(raw) != 32 {
		return "", fieldErr(field, "must be a base64-encoded 32-byte key")
	}
	return hex.EncodeToString(raw), nil
}

func checkRange(field, value string) error {
	if value == "" {
		return nil
	}
	if !rangeRe.MatchString(value) {
		return fieldErr(field, `must be "N" or "A-B"`)
	}
	lo, hi, found := strings.Cut(value, "-")
	l, err := strconv.ParseUint(lo, 10, 32)
	if err != nil {
		return fieldErr(field, "value out of range")
	}
	if found {
		h, err := strconv.ParseUint(hi, 10, 32)
		if err != nil {
			return fieldErr(field, "value out of range")
		}
		if h < l {
			return fieldErr(field, "range end is below range start")
		}
	}
	return nil
}

func parseLoopbackListen(field, value string) (netip.AddrPort, error) {
	ap, err := netip.ParseAddrPort(value)
	if err != nil {
		return netip.AddrPort{}, fieldErr(field, "must be 127.0.0.1:<port>")
	}
	if ap.Addr() != netip.AddrFrom4([4]byte{127, 0, 0, 1}) {
		return netip.AddrPort{}, fieldErr(field, "only 127.0.0.1 is allowed (loopback-only invariant)")
	}
	if ap.Port() == 0 {
		return netip.AddrPort{}, fieldErr(field, "port must be in 1..65535")
	}
	return ap, nil
}

// Validate checks every field and precomputes the parsed values.
func Validate(cfg *Config) (*Validated, error) {
	if cfg.Version != 1 {
		return nil, fieldErr("version", "unsupported schema version")
	}
	v := &Validated{Raw: cfg}
	var err error

	// Interface.
	if v.privateKeyHex, err = decodeKey("interface.privateKey", cfg.Interface.PrivateKey, false); err != nil {
		return nil, err
	}
	if len(cfg.Interface.Addresses) == 0 || len(cfg.Interface.Addresses) > 8 {
		return nil, fieldErr("interface.addresses", "expected 1..8 IPv4 /32 addresses")
	}
	for _, a := range cfg.Interface.Addresses {
		p, err := netip.ParsePrefix(a)
		if err != nil || !p.Addr().Is4() || p.Bits() != 32 {
			return nil, fieldErr("interface.addresses", "each entry must be an IPv4 /32 prefix")
		}
		v.Addresses = append(v.Addresses, p.Addr())
	}
	if cfg.Interface.MTU < 576 || cfg.Interface.MTU > 1500 {
		return nil, fieldErr("interface.mtu", "must be in 576..1500")
	}
	v.MTU = cfg.Interface.MTU
	if len(cfg.Interface.DNS) == 0 || len(cfg.Interface.DNS) > 4 {
		return nil, fieldErr("interface.dns", "expected 1..4 IPv4 resolver addresses")
	}
	for _, d := range cfg.Interface.DNS {
		a, err := netip.ParseAddr(d)
		if err != nil || !a.Is4() || a.IsUnspecified() {
			return nil, fieldErr("interface.dns", "each entry must be an IPv4 address")
		}
		v.DNS = append(v.DNS, a)
	}

	// Peer.
	if v.publicKeyHex, err = decodeKey("peer.publicKey", cfg.Peer.PublicKey, false); err != nil {
		return nil, err
	}
	if v.presharedKeyHex, err = decodeKey("peer.presharedKey", cfg.Peer.PresharedKey, true); err != nil {
		return nil, err
	}
	ep, err := netip.ParseAddrPort(cfg.Peer.Endpoint)
	if err != nil || !ep.Addr().Is4() {
		return nil, fieldErr("peer.endpoint", "must be an IPv4 literal with port (names are resolved by the backend)")
	}
	if ep.Port() == 0 || ep.Addr().IsUnspecified() || ep.Addr().IsMulticast() {
		return nil, fieldErr("peer.endpoint", "invalid address or port (port must be in 1..65535)")
	}
	v.Endpoint = ep
	if len(cfg.Peer.AllowedIPs) == 0 || len(cfg.Peer.AllowedIPs) > 64 {
		return nil, fieldErr("peer.allowedIPs", "expected 1..64 IPv4 prefixes")
	}
	coversAll := false
	for _, a := range cfg.Peer.AllowedIPs {
		p, err := netip.ParsePrefix(a)
		if err != nil || !p.Addr().Is4() || p.Masked() != p {
			return nil, fieldErr("peer.allowedIPs", "each entry must be a canonical IPv4 prefix")
		}
		if p.Bits() == 0 {
			coversAll = true
		}
		v.allowedIPs = append(v.allowedIPs, p)
	}
	if !coversAll {
		return nil, fieldErr("peer.allowedIPs", "must include 0.0.0.0/0 (a partial tunnel breaks fail-closed routing)")
	}
	if err := checkRange("peer.persistentKeepalive", cfg.Peer.PersistentKeepalive); err != nil {
		return nil, err
	}
	if err := checkMaxRange("peer.persistentKeepalive", cfg.Peer.PersistentKeepalive, 65535); err != nil {
		return nil, err
	}

	// Obfuscation.
	o := &cfg.Obfuscation
	if o.Jc > 128 {
		return nil, fieldErr("obfuscation.jc", "must be in 0..128")
	}
	if o.Jmax > 1280 {
		return nil, fieldErr("obfuscation.jmax", "must be in 0..1280")
	}
	if o.Jmin > o.Jmax {
		return nil, fieldErr("obfuscation.jmin", "must not exceed jmax")
	}
	for name, s := range map[string]uint32{"s1": o.S1, "s2": o.S2, "s3": o.S3, "s4": o.S4} {
		if s > 65535 {
			return nil, fieldErr("obfuscation."+name, "must be in 0..65535")
		}
	}
	for _, f := range []struct{ name, val string }{
		{"h1", o.H1}, {"h2", o.H2}, {"h3", o.H3}, {"h4", o.H4},
		{"contentPaddingAddition", o.ContentPaddingAddition},
		{"rekeyAfterTime", o.RekeyAfterTime}, {"rekeyTimeout", o.RekeyTimeout},
		{"rejectAfterTime", o.RejectAfterTime}, {"keepaliveTimeout", o.KeepaliveTimeout},
		{"maxHandshakeAttempts", o.MaxHandshakeAttempts},
	} {
		if err := checkRange("obfuscation."+f.name, f.val); err != nil {
			return nil, err
		}
	}
	for _, f := range []struct{ name, val string }{
		{"i1", o.I1}, {"i2", o.I2}, {"i3", o.I3}, {"i4", o.I4}, {"i5", o.I5},
	} {
		if len(f.val) > maxChainLen {
			return nil, fieldErr("obfuscation."+f.name, "chain is too long")
		}
		if strings.ContainsAny(f.val, "\r\n\x00") {
			return nil, fieldErr("obfuscation."+f.name, "must be a single line")
		}
		if f.val != "" && (!strings.HasPrefix(strings.TrimSpace(f.val), "<") || !strings.HasSuffix(strings.TrimSpace(f.val), ">")) {
			return nil, fieldErr("obfuscation."+f.name, "must be a <tag> chain")
		}
	}
	if v.headerKeyHex, err = decodeKey("obfuscation.headerProtectionKey", o.HeaderProtectionKey, true); err != nil {
		return nil, err
	}

	// Listeners.
	if v.SocksAddr, err = parseLoopbackListen("listen.socks", cfg.Listen.Socks); err != nil {
		return nil, err
	}
	if v.HTTPAddr, err = parseLoopbackListen("listen.http", cfg.Listen.HTTP); err != nil {
		return nil, err
	}
	if v.SocksAddr == v.HTTPAddr {
		return nil, fieldErr("listen", "socks and http must use different ports")
	}

	if cfg.StatusPath != "" {
		if !filepath.IsAbs(cfg.StatusPath) || filepath.Clean(cfg.StatusPath) != cfg.StatusPath {
			return nil, fieldErr("statusPath", "must be a clean absolute path")
		}
	}
	v.StatusPath = cfg.StatusPath
	return v, nil
}

func checkMaxRange(field, value string, max uint64) error {
	if value == "" {
		return nil
	}
	for _, part := range strings.Split(value, "-") {
		n, _ := strconv.ParseUint(part, 10, 64)
		if n > max {
			return fieldErr(field, fmt.Sprintf("must not exceed %d", max))
		}
	}
	return nil
}

// UAPIOptions tunes the generated UAPI text.
type UAPIOptions struct {
	// ListenPort sets listen_port (0 = random, the default for a client).
	ListenPort uint16
	// ForceKeepalive overrides persistent_keepalive_interval (used by probe
	// to trigger an immediate handshake). Empty keeps the configured value.
	ForceKeepalive string
}

// UAPI renders the configuration as amneziawg-go "set" operation text, in a
// fixed order. The result contains key material: never log it.
func (v *Validated) UAPI(opts UAPIOptions) string {
	o := &v.Raw.Obfuscation
	var b strings.Builder
	line := func(k, val string) {
		b.WriteString(k)
		b.WriteByte('=')
		b.WriteString(val)
		b.WriteByte('\n')
	}
	num := func(k string, n uint32) {
		if n != 0 {
			line(k, strconv.FormatUint(uint64(n), 10))
		}
	}
	str := func(k, s string) {
		if s != "" {
			line(k, s)
		}
	}
	line("private_key", v.privateKeyHex)
	if opts.ListenPort != 0 {
		line("listen_port", strconv.Itoa(int(opts.ListenPort)))
	}
	num("jc", o.Jc)
	num("jmin", o.Jmin)
	num("jmax", o.Jmax)
	num("s1", o.S1)
	num("s2", o.S2)
	num("s3", o.S3)
	num("s4", o.S4)
	str("h1", o.H1)
	str("h2", o.H2)
	str("h3", o.H3)
	str("h4", o.H4)
	str("i1", strings.TrimSpace(o.I1))
	str("i2", strings.TrimSpace(o.I2))
	str("i3", strings.TrimSpace(o.I3))
	str("i4", strings.TrimSpace(o.I4))
	str("i5", strings.TrimSpace(o.I5))
	str("header_protection_key", v.headerKeyHex)
	str("content_padding_addition", o.ContentPaddingAddition)
	str("rekey_after_time", o.RekeyAfterTime)
	str("rekey_timeout", o.RekeyTimeout)
	str("reject_after_time", o.RejectAfterTime)
	str("keepalive_timeout", o.KeepaliveTimeout)
	str("max_handshake_attempts", o.MaxHandshakeAttempts)
	if o.RandomTrailers {
		line("random_trailers", "true")
	}
	if o.DisableCookies {
		line("disable_cookies", "true")
	}
	line("public_key", v.publicKeyHex)
	str("preshared_key", v.presharedKeyHex)
	line("endpoint", v.Endpoint.String())
	keepalive := v.Raw.Peer.PersistentKeepalive
	if opts.ForceKeepalive != "" {
		keepalive = opts.ForceKeepalive
	}
	str("persistent_keepalive_interval", keepalive)
	line("replace_allowed_ips", "true")
	for _, p := range v.allowedIPs {
		line("allowed_ip", p.String())
	}
	return b.String()
}
