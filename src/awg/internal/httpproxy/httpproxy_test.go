package httpproxy

import (
	"bufio"
	"bytes"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"testing"
	"time"

	"vpnguard.local/awg/internal/testnet"
	"vpnguard.local/awg/internal/upstream"
)

func startProxy(t *testing.T, hosts map[string][]string) (*Server, string) {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	s := &Server{Dialer: &upstream.Dialer{Net: &testnet.Loopback{Hosts: hosts}, Timeout: 2 * time.Second}}
	s.Serve(ln)
	t.Cleanup(func() { s.Close() })
	return s, ln.Addr().String()
}

func TestAbsoluteFormForwarding(t *testing.T) {
	var seen http.Header
	var seenURI string
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seen = r.Header.Clone()
		seenURI = r.RequestURI
		body, _ := io.ReadAll(r.Body)
		w.Header().Set("X-Origin", "yes")
		_, _ = w.Write(append([]byte("echo:"), body...))
	}))
	defer origin.Close()
	ou, _ := url.Parse(origin.URL)
	_, port, _ := net.SplitHostPort(ou.Host)
	_, proxy := startProxy(t, map[string][]string{"origin.example.com": {"127.0.0.1"}})

	pu, _ := url.Parse("http://" + proxy)
	client := &http.Client{Transport: &http.Transport{Proxy: http.ProxyURL(pu)}, Timeout: 5 * time.Second}
	req, _ := http.NewRequest("POST", "http://origin.example.com:"+port+"/path?q=1", strings.NewReader("payload"))
	req.Header.Set("Proxy-Authorization", "Basic c2VjcmV0")
	req.Header.Set("Proxy-Connection", "keep-alive")
	req.Header.Set("Connection", "X-Hop")
	req.Header.Set("X-Hop", "drop-me")
	req.Header.Set("X-Keep", "keep-me")
	resp, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != 200 || string(body) != "echo:payload" || resp.Header.Get("X-Origin") != "yes" {
		t.Fatalf("status=%d body=%q", resp.StatusCode, body)
	}
	if seenURI != "/path?q=1" {
		t.Fatalf("origin saw URI %q", seenURI)
	}
	for _, h := range []string{"Proxy-Authorization", "Proxy-Connection", "X-Hop", "X-Forwarded-For", "X-Forwarded-Host", "X-Forwarded-Proto", "Forwarded", "Via"} {
		if seen.Get(h) != "" {
			t.Errorf("header %s leaked to origin", h)
		}
	}
	if seen.Get("X-Keep") != "keep-me" {
		t.Error("end-to-end header dropped")
	}
}

func TestRejectsNonProxyRequests(t *testing.T) {
	_, proxy := startProxy(t, nil)
	for _, raw := range []string{
		"GET / HTTP/1.1\r\nHost: example.com\r\n\r\n",
		"GET https://example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n",
		"GET http://user:pw@example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n",
	} {
		c, err := net.Dial("tcp4", proxy)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = c.Write([]byte(raw))
		resp, err := http.ReadResponse(bufio.NewReader(c), nil)
		c.Close()
		if err != nil || resp.StatusCode != http.StatusBadRequest {
			t.Fatalf("%q: %v %v", raw, resp, err)
		}
	}
}

func TestConnectTunnel(t *testing.T) {
	echo, stop, err := testnet.TCPEcho()
	if err != nil {
		t.Fatal(err)
	}
	defer stop()
	s, proxy := startProxy(t, map[string][]string{"echo.example.com": {"127.0.0.1"}})
	c, err := net.Dial("tcp4", proxy)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	// Send the first tunneled bytes together with the CONNECT request: they
	// must not be lost in the server's read buffer.
	target := net_join("echo.example.com", echo.Port())
	_, _ = c.Write([]byte("CONNECT " + target + " HTTP/1.1\r\nHost: " + target + "\r\n\r\nearly-bytes"))
	br := bufio.NewReader(c)
	resp, err := http.ReadResponse(br, &http.Request{Method: "CONNECT"})
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("CONNECT: %v %v", resp, err)
	}
	got := make([]byte, len("early-bytes"))
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.ReadFull(br, got); err != nil || string(got) != "early-bytes" {
		t.Fatalf("early bytes: %q %v", got, err)
	}
	big := bytes.Repeat([]byte("0123456789"), 50_000)
	go func() { _, _ = c.Write(big) }()
	back := make([]byte, len(big))
	if _, err := io.ReadFull(br, back); err != nil || !bytes.Equal(back, big) {
		t.Fatalf("bulk: %v", err)
	}
	if s.Tunnels() != 1 {
		t.Fatalf("tunnels=%d", s.Tunnels())
	}
}

func TestConnectFailures(t *testing.T) {
	_, proxy := startProxy(t, nil)
	ln, _ := net.Listen("tcp4", "127.0.0.1:0")
	dead := ln.Addr().String()
	ln.Close()
	for target, want := range map[string]int{
		dead:                      http.StatusBadGateway,
		"nowhere.example.com:443": http.StatusBadGateway,
		"[2001:db8::1]:443":       http.StatusBadGateway,
		"no-port.example.com":     http.StatusBadRequest,
		"example.com:0":           http.StatusBadRequest,
	} {
		c, err := net.Dial("tcp4", proxy)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = c.Write([]byte("CONNECT " + target + " HTTP/1.1\r\nHost: " + target + "\r\n\r\n"))
		resp, err := http.ReadResponse(bufio.NewReader(c), &http.Request{Method: "CONNECT"})
		c.Close()
		if err != nil || resp.StatusCode != want {
			t.Fatalf("%s: got %v %v, want %d", target, resp, err, want)
		}
	}
}

func TestCloseEndsTunnels(t *testing.T) {
	echo, stop, _ := testnet.TCPEcho()
	defer stop()
	ln, _ := net.Listen("tcp4", "127.0.0.1:0")
	s := &Server{Dialer: &upstream.Dialer{Net: &testnet.Loopback{}}}
	s.Serve(ln)
	c, _ := net.Dial("tcp4", ln.Addr().String())
	defer c.Close()
	_, _ = c.Write([]byte("CONNECT " + echo.String() + " HTTP/1.1\r\nHost: x\r\n\r\n"))
	br := bufio.NewReader(c)
	if resp, err := http.ReadResponse(br, &http.Request{Method: "CONNECT"}); err != nil || resp.StatusCode != 200 {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() { s.Close(); close(done) }()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("Close hung on a live tunnel")
	}
	_ = c.SetReadDeadline(time.Now().Add(2 * time.Second))
	if _, err := br.ReadByte(); err == nil {
		t.Fatal("tunnel still open after Close")
	}
}

func net_join(host string, port uint16) string {
	return net.JoinHostPort(host, strconv.Itoa(int(port)))
}
