// Command nukero-awg is the AmneziaWG upstream engine of Nukero: an
// amneziawg-go device on an in-process netstack, exposed as a loopback SOCKS5
// (CONNECT + UDP ASSOCIATE) and HTTP proxy in place of Xray.
//
//	nukero-awg run   -c <awg.json>
//	nukero-awg check -c <awg.json|->
//	nukero-awg probe --bind-interface <if> [--timeout 3]   (config on stdin)
//	nukero-awg genkey | pubkey | version
//
// Nothing this program prints contains key material, except genkey/pubkey
// output, which is meant to be redirected into a private file.
package main

import (
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"os/signal"
	"runtime"
	"runtime/debug"
	"strings"
	"syscall"
	"time"

	"nukero.local/awg/internal/bind"
	"nukero.local/awg/internal/config"
	"nukero.local/awg/internal/daemon"
	"nukero.local/awg/internal/tunnel"
)

// Version of the helper (independent of the app version).
const Version = "1.0.0"

const usage = `usage:
  nukero-awg run   -c <awg.json>
  nukero-awg check -c <awg.json|->
  nukero-awg probe --bind-interface <ifname> [--timeout <seconds>]  (config on stdin)
  nukero-awg genkey
  nukero-awg pubkey  (private key on stdin)
  nukero-awg version
`

func main() {
	if len(os.Args) < 2 {
		fmt.Fprint(os.Stderr, usage)
		os.Exit(2)
	}
	cmd, args := os.Args[1], os.Args[2:]
	var code int
	switch cmd {
	case "run":
		code = cmdRun(args)
	case "check":
		code = cmdCheck(args)
	case "probe":
		code = cmdProbe(args)
	case "genkey":
		code = cmdGenkey()
	case "pubkey":
		code = cmdPubkey()
	case "version", "--version", "-v":
		fmt.Println(versionString())
	case "help", "--help", "-h":
		fmt.Print(usage)
	default:
		fmt.Fprintf(os.Stderr, "nukero-awg: unknown command %q\n%s", cmd, usage)
		code = 2
	}
	os.Exit(code)
}

func versionString() string {
	awg := "unknown"
	goVer := "unknown"
	if bi, ok := debug.ReadBuildInfo(); ok {
		goVer = bi.GoVersion
		for _, dep := range bi.Deps {
			if dep.Path == "github.com/amnezia-vpn/amneziawg-go/v3" {
				awg = dep.Version
			}
		}
	}
	return fmt.Sprintf("nukero-awg %s (amneziawg-go %s, %s)", Version, awg, goVer)
}

func loadConfig(path string) (*config.Validated, error) {
	if path == "" {
		return nil, errors.New("config path is required (-c)")
	}
	var r io.Reader
	if path == "-" {
		r = os.Stdin
	} else {
		f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
		if err != nil {
			return nil, errors.New("cannot open config file")
		}
		defer f.Close()
		r = f
	}
	return config.Parse(r)
}

// daemonThreads caps the Go threads that run code at once. With one per core the packet
// pipeline spends much of its CPU waking idle threads; two cut CPU per byte by about 20%
// at 75 Mbit/s and by half at full speed. Two, not
// one, so a busy goroutine never stalls the tunnel.
const daemonThreads = 2

// capThreads applies daemonThreads unless GOMAXPROCS is set explicitly.
func capThreads() {
	if os.Getenv("GOMAXPROCS") == "" {
		runtime.GOMAXPROCS(min(daemonThreads, runtime.NumCPU()))
	}
}

func cmdRun(args []string) int {
	capThreads()
	fs := flag.NewFlagSet("run", flag.ContinueOnError)
	path := fs.String("c", "", "config file")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	logger := log.New(os.Stderr, "", log.LstdFlags)
	v, err := loadConfig(*path)
	if err != nil {
		logger.Printf("nukero-awg: %v", err)
		return 1
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	// launchd's ExitTimeOut is 5 s: never take longer than 3 s to exit.
	go func() {
		<-ctx.Done()
		time.Sleep(3 * time.Second)
		logger.Printf("nukero-awg: shutdown timed out, exiting")
		os.Exit(0)
	}()
	if err := daemon.Run(ctx, v, daemon.Options{ErrorLog: logger.Printf}); err != nil {
		logger.Printf("nukero-awg: %v", err)
		return 1
	}
	return 0
}

func cmdCheck(args []string) int {
	fs := flag.NewFlagSet("check", flag.ContinueOnError)
	path := fs.String("c", "", "config file or - for stdin")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	v, err := loadConfig(*path)
	if err == nil {
		err = tunnel.Apply(v)
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "nukero-awg: %s\n", oneLine(err.Error()))
		return 1
	}
	fmt.Println("configuration ok")
	return 0
}

type probeResult struct {
	Reachable bool    `json:"reachable"`
	LatencyMs *int64  `json:"latencyMs"`
	Error     *string `json:"error"`
}

func cmdProbe(args []string) int {
	fs := flag.NewFlagSet("probe", flag.ContinueOnError)
	ifName := fs.String("bind-interface", "", "physical interface to send from")
	timeout := fs.Float64("timeout", 3, "seconds to wait for the handshake")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	emit := func(r probeResult) int {
		_ = json.NewEncoder(os.Stdout).Encode(r)
		return 0
	}
	fail := func(msg string) int {
		m := oneLine(msg)
		return emit(probeResult{Error: &m})
	}
	if *ifName == "" || *timeout <= 0 || *timeout > 30 {
		return fail("probe needs --bind-interface and a timeout in (0, 30] seconds")
	}
	v, err := config.Parse(io.LimitReader(os.Stdin, config.MaxConfigBytes+1))
	if err != nil {
		return fail(err.Error())
	}
	b, err := bind.NewBound(*ifName)
	if err != nil {
		return fail(err.Error())
	}
	start := time.Now()
	tun, err := tunnel.Start(v, b, tunnel.Options{UAPI: config.UAPIOptions{ForceKeepalive: daemon.DefaultKeepalive}})
	if err != nil {
		return fail(err.Error())
	}
	defer tun.Close()
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(*timeout*float64(time.Second)))
	defer cancel()
	if _, err := tun.WaitHandshake(ctx); err != nil {
		return fail("no handshake within timeout")
	}
	latency := time.Since(start)
	if st, err := tun.Stats(); err == nil && st.HandshakeRTT > 0 {
		latency = st.HandshakeRTT
	}
	ms := latency.Milliseconds()
	if ms < 1 {
		ms = 1
	}
	return emit(probeResult{Reachable: true, LatencyMs: &ms})
}

func cmdGenkey() int {
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		fmt.Fprintln(os.Stderr, "nukero-awg: key generation failed")
		return 1
	}
	// Curve25519 clamping, as `wg genkey` does.
	raw[0] &= 248
	raw[31] = (raw[31] & 127) | 64
	fmt.Println(base64.StdEncoding.EncodeToString(raw[:]))
	return 0
}

func cmdPubkey() int {
	data, err := io.ReadAll(io.LimitReader(os.Stdin, 1024))
	if err != nil {
		fmt.Fprintln(os.Stderr, "nukero-awg: read failed")
		return 1
	}
	raw, err := base64.StdEncoding.Strict().DecodeString(strings.TrimSpace(string(data)))
	if err != nil || len(raw) != 32 {
		fmt.Fprintln(os.Stderr, "nukero-awg: stdin must be a base64-encoded 32-byte private key")
		return 1
	}
	k, err := ecdh.X25519().NewPrivateKey(raw)
	if err != nil {
		fmt.Fprintln(os.Stderr, "nukero-awg: invalid private key")
		return 1
	}
	fmt.Println(base64.StdEncoding.EncodeToString(k.PublicKey().Bytes()))
	return 0
}

func oneLine(s string) string {
	s = strings.ReplaceAll(s, "\n", " ")
	if len(s) > 300 {
		s = s[:300]
	}
	return s
}
