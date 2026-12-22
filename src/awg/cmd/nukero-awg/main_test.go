package main

import (
	"bytes"
	"crypto/ecdh"
	"encoding/base64"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"testing"
	"time"

	"nukero.local/awg/internal/testnet"
)

// The test binary re-executes itself as nukero-awg when this is set.
const reexecEnv = "NUKERO_AWG_TEST_MAIN"

func TestMain(m *testing.M) {
	if os.Getenv(reexecEnv) == "1" {
		main()
		return
	}
	os.Exit(m.Run())
}

func helper(args ...string) *exec.Cmd {
	cmd := exec.Command(os.Args[0], args...)
	cmd.Args[0] = "nukero-awg"
	cmd.Env = append(os.Environ(), reexecEnv+"=1")
	return cmd
}

func runHelper(t *testing.T, stdin []byte, args ...string) (stdout, stderr string, code int) {
	t.Helper()
	cmd := helper(args...)
	cmd.Stdin = bytes.NewReader(stdin)
	var out, errb bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errb
	err := cmd.Run()
	code = 0
	if ee, ok := err.(*exec.ExitError); ok {
		code = ee.ExitCode()
	} else if err != nil {
		t.Fatal(err)
	}
	return out.String(), errb.String(), code
}

func noSecrets(t *testing.T, text string, secrets []string) {
	t.Helper()
	for _, s := range secrets {
		if strings.Contains(text, s) {
			t.Fatalf("output leaks key material: %q", text)
		}
	}
}

func TestCheck(t *testing.T) {
	pair := testnet.NewPair(t)
	good, _ := json.Marshal(pair.Client)
	if out, errOut, code := runHelper(t, good, "check", "-c", "-"); code != 0 {
		t.Fatalf("valid config: code=%d out=%q err=%q", code, out, errOut)
	}
	path := filepath.Join(t.TempDir(), "awg.json")
	if err := os.WriteFile(path, good, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, _, code := runHelper(t, nil, "check", "-c", path); code != 0 {
		t.Fatalf("valid config file: code=%d", code)
	}
	// A symlinked config is refused (O_NOFOLLOW).
	link := filepath.Join(t.TempDir(), "link.json")
	_ = os.Symlink(path, link)
	if _, _, code := runHelper(t, nil, "check", "-c", link); code != 1 {
		t.Fatalf("symlink accepted: code=%d", code)
	}

	bad := *pair.Client
	bad.Obfuscation.H2 = bad.Obfuscation.H1 // overlapping headers: only the device rejects this
	doc, _ := json.Marshal(bad)
	_, errOut, code := runHelper(t, doc, "check", "-c", "-")
	if code != 1 || !strings.Contains(errOut, "headers must not overlap") {
		t.Fatalf("overlap: code=%d err=%q", code, errOut)
	}
	noSecrets(t, errOut, pair.Secrets)

	bad = *pair.Client
	bad.Obfuscation.S1 = 1 // header protection needs larger S1..S4
	doc, _ = json.Marshal(bad)
	if _, errOut, code := runHelper(t, doc, "check", "-c", "-"); code != 1 || strings.Count(errOut, "\n") != 1 {
		t.Fatalf("small S1: code=%d err=%q", code, errOut)
	}

	bad = *pair.Client
	bad.Obfuscation.I1 = "<zz 1>"
	doc, _ = json.Marshal(bad)
	if _, errOut, code := runHelper(t, doc, "check", "-c", "-"); code != 1 || !strings.Contains(errOut, "I1") {
		t.Fatalf("bad I1: code=%d err=%q", code, errOut)
	}
}

func TestProbe(t *testing.T) {
	pair := testnet.NewPair(t)
	doc, _ := json.Marshal(pair.Client)
	out, errOut, code := runHelper(t, doc, "probe", "--bind-interface", "lo0", "--timeout", "3")
	if code != 0 {
		t.Fatalf("code=%d err=%q", code, errOut)
	}
	var res probeResult
	if err := json.Unmarshal([]byte(out), &res); err != nil {
		t.Fatalf("probe output %q: %v", out, err)
	}
	if !res.Reachable || res.LatencyMs == nil || *res.LatencyMs < 1 || *res.LatencyMs > 3000 || res.Error != nil {
		t.Fatalf("probe result %q", out)
	}
	noSecrets(t, out+errOut, pair.Secrets)

	// Nobody answers: unreachable within the timeout, still exit 0.
	dead := *pair.Client
	dead.Peer.Endpoint = "127.0.0.1:9"
	doc, _ = json.Marshal(dead)
	start := time.Now()
	out, _, code = runHelper(t, doc, "probe", "--bind-interface", "lo0", "--timeout", "0.5")
	if code != 0 || time.Since(start) > 5*time.Second {
		t.Fatalf("dead probe code=%d took %v", code, time.Since(start))
	}
	res = probeResult{}
	_ = json.Unmarshal([]byte(out), &res)
	if res.Reachable || res.LatencyMs != nil || res.Error == nil {
		t.Fatalf("dead probe result %q", out)
	}

	out, _, _ = runHelper(t, doc, "probe", "--bind-interface", "no-such-if0")
	if !strings.Contains(out, `"reachable":false`) || !strings.Contains(out, "unknown interface") {
		t.Fatalf("bad interface: %q", out)
	}
}

func TestRunStopsOnSIGTERM(t *testing.T) {
	pair := testnet.NewPair(t)
	doc, _ := json.Marshal(pair.Client)
	path := filepath.Join(t.TempDir(), "awg.json")
	if err := os.WriteFile(path, doc, 0o600); err != nil {
		t.Fatal(err)
	}
	cmd := helper("run", "-c", path)
	var errb bytes.Buffer
	cmd.Stderr = &errb
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(10 * time.Second)
	for {
		data, err := os.ReadFile(pair.Client.StatusPath)
		if err == nil && strings.Contains(string(data), `"up":true`) && !strings.Contains(string(data), `"lastHandshakeUnix":0`) {
			break
		}
		if time.Now().After(deadline) {
			_ = cmd.Process.Kill()
			t.Fatalf("daemon never reported a handshake; stderr=%q", errb.String())
		}
		time.Sleep(50 * time.Millisecond)
	}
	c, rep, err := testnet.SocksConnect(pair.Client.Listen.Socks, testnet.ServerIP, 7)
	if err != nil || rep != 0 {
		t.Fatalf("socks through running daemon: %v", err)
	}
	defer c.Close()

	start := time.Now()
	_ = cmd.Process.Signal(syscall.SIGTERM)
	if err := cmd.Wait(); err != nil {
		t.Fatalf("exit: %v stderr=%q", err, errb.String())
	}
	if d := time.Since(start); d > 3*time.Second {
		t.Fatalf("shutdown took %v", d)
	}
	noSecrets(t, errb.String(), pair.Secrets)
}

func TestRunRejectsBadConfig(t *testing.T) {
	pair := testnet.NewPair(t)
	bad := *pair.Client
	bad.Listen.Socks = "0.0.0.0:18088"
	doc, _ := json.Marshal(bad)
	path := filepath.Join(t.TempDir(), "awg.json")
	_ = os.WriteFile(path, doc, 0o600)
	_, errOut, code := runHelper(t, nil, "run", "-c", path)
	if code != 1 || !strings.Contains(errOut, "loopback") {
		t.Fatalf("code=%d err=%q", code, errOut)
	}
	noSecrets(t, errOut, pair.Secrets)
}

func TestKeys(t *testing.T) {
	priv, _, code := runHelper(t, nil, "genkey")
	if code != 0 {
		t.Fatal("genkey failed")
	}
	raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(priv))
	if err != nil || len(raw) != 32 || raw[0]&7 != 0 || raw[31]&0x80 != 0 || raw[31]&0x40 == 0 {
		t.Fatalf("genkey output is not a clamped key")
	}
	pub, _, code := runHelper(t, []byte(priv), "pubkey")
	if code != 0 {
		t.Fatal("pubkey failed")
	}
	k, _ := ecdh.X25519().NewPrivateKey(raw)
	if strings.TrimSpace(pub) != base64.StdEncoding.EncodeToString(k.PublicKey().Bytes()) {
		t.Fatal("pubkey mismatch")
	}
	if _, _, code := runHelper(t, []byte("not a key"), "pubkey"); code != 1 {
		t.Fatal("garbage accepted by pubkey")
	}
}

func TestVersionAndUsage(t *testing.T) {
	out, _, code := runHelper(t, nil, "version")
	if code != 0 || !strings.HasPrefix(out, "nukero-awg "+Version) {
		t.Fatalf("version: %q", out)
	}
	if _, _, code := runHelper(t, nil, "frobnicate"); code != 2 {
		t.Fatalf("unknown command code=%d", code)
	}
}

func TestCapThreads(t *testing.T) {
	before := runtime.GOMAXPROCS(0)
	defer runtime.GOMAXPROCS(before)

	t.Setenv("GOMAXPROCS", "3")
	runtime.GOMAXPROCS(3)
	capThreads()
	if got := runtime.GOMAXPROCS(0); got != 3 {
		t.Fatalf("explicit GOMAXPROCS overridden: %d", got)
	}

	t.Setenv("GOMAXPROCS", "")
	capThreads()
	if got, want := runtime.GOMAXPROCS(0), min(daemonThreads, runtime.NumCPU()); got != want {
		t.Fatalf("GOMAXPROCS = %d, want %d", got, want)
	}
}
