// Package httpproxy implements the loopback HTTP proxy front-end of
// nukero-awg: CONNECT tunnels and absolute-form http:// requests, both
// dialed inside the tunnel. No caching, no X-Forwarded-*, hop-by-hop and
// Proxy-* headers are stripped. Destinations are never logged.
package httpproxy

import (
	"context"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"nukero.local/awg/internal/upstream"
)

var (
	connectOK    = []byte("HTTP/1.1 200 Connection Established\r\n\r\n")
	proxyBufPool = &httpBufPool{
		pool: sync.Pool{New: func() any { b := make([]byte, 32*1024); return &b }},
	}
)

type httpBufPool struct{ pool sync.Pool }

func (p *httpBufPool) Get() []byte  { return *(p.pool.Get().(*[]byte)) }
func (p *httpBufPool) Put(b []byte) { p.pool.Put(&b) }

// Server is the HTTP proxy.
type Server struct {
	Dialer *upstream.Dialer
	Conns  *upstream.Limiter // shared TCP connection budget

	srv     *http.Server
	proxy   *httputil.ReverseProxy
	tr      *http.Transport
	ctx     context.Context
	cancel  context.CancelFunc
	tunnels atomic.Int64
	done    chan struct{}
}

// Serve starts serving on ln and returns immediately; call Close to stop.
func (s *Server) Serve(ln net.Listener) {
	s.ctx, s.cancel = context.WithCancel(context.Background())
	if s.Conns == nil {
		s.Conns = upstream.NewLimiter(4096)
	}
	s.tr = &http.Transport{
		Proxy:                 nil,
		DialContext:           s.Dialer.DialContext,
		ForceAttemptHTTP2:     false,
		DisableCompression:    true,
		MaxIdleConns:          64,
		MaxIdleConnsPerHost:   8,
		IdleConnTimeout:       90 * time.Second,
		ResponseHeaderTimeout: 60 * time.Second,
		ExpectContinueTimeout: time.Second,
	}
	s.proxy = &httputil.ReverseProxy{
		Rewrite: func(r *httputil.ProxyRequest) {
			// Keep the absolute URL and Host exactly as requested; Rewrite
			// (unlike Director) adds no X-Forwarded-* headers.
			r.Out.URL = r.In.URL
			r.Out.Host = r.In.Host
			r.Out.Header.Del("Proxy-Authorization")
			r.Out.Header.Del("Proxy-Connection")
		},
		Transport:     s.tr,
		BufferPool:    proxyBufPool,
		FlushInterval: -1,
		ErrorLog:      log.New(io.Discard, "", 0),
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, err error) {
			w.WriteHeader(statusFor(err))
		},
	}
	s.srv = &http.Server{
		Handler:           s,
		ReadHeaderTimeout: 30 * time.Second,
		IdleTimeout:       120 * time.Second,
		MaxHeaderBytes:    64 << 10,
		ErrorLog:          log.New(io.Discard, "", 0),
		BaseContext:       func(net.Listener) context.Context { return s.ctx },
	}
	s.done = make(chan struct{})
	go func() {
		defer close(s.done)
		_ = s.srv.Serve(&limitListener{Listener: ln, lim: s.Conns})
	}()
}

// Close stops the server and closes all connections, tunnels included.
func (s *Server) Close() error {
	s.cancel()
	err := s.srv.Close()
	s.tr.CloseIdleConnections()
	<-s.done
	return err
}

// Tunnels reports live CONNECT tunnels.
func (s *Server) Tunnels() int64 { return s.tunnels.Load() }

func statusFor(err error) int {
	if errors.Is(err, upstream.ErrTimeout) || errors.Is(err, context.DeadlineExceeded) {
		return http.StatusGatewayTimeout
	}
	return http.StatusBadGateway
}

// ServeHTTP dispatches CONNECT and absolute-form requests.
func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method == http.MethodConnect {
		s.handleConnect(w, r)
		return
	}
	if r.URL == nil || !r.URL.IsAbs() || r.URL.Scheme != "http" || r.URL.Host == "" {
		http.Error(w, "this is a proxy: absolute-form http:// requests or CONNECT only", http.StatusBadRequest)
		return
	}
	if r.URL.User != nil {
		http.Error(w, "credentials in proxy URL are not supported", http.StatusBadRequest)
		return
	}
	s.proxy.ServeHTTP(w, r)
}

func (s *Server) handleConnect(w http.ResponseWriter, r *http.Request) {
	host, portStr, err := net.SplitHostPort(r.Host)
	if err != nil {
		http.Error(w, "CONNECT target must be host:port", http.StatusBadRequest)
		return
	}
	port, err := strconv.ParseUint(portStr, 10, 16)
	if err != nil || port == 0 {
		http.Error(w, "invalid port", http.StatusBadRequest)
		return
	}
	hj, ok := w.(http.Hijacker)
	if !ok {
		http.Error(w, "hijacking not supported", http.StatusInternalServerError)
		return
	}
	out, err := s.Dialer.DialTCP(r.Context(), strings.TrimSpace(host), uint16(port))
	if err != nil {
		w.WriteHeader(statusFor(err))
		return
	}
	conn, rw, err := hj.Hijack()
	if err != nil {
		_ = out.Close()
		return
	}
	s.tunnels.Add(1)
	defer s.tunnels.Add(-1)
	_ = conn.SetDeadline(time.Time{})
	if _, err := conn.Write(connectOK); err != nil {
		_ = conn.Close()
		_ = out.Close()
		return
	}
	client := net.Conn(conn)
	if n := rw.Reader.Buffered(); n > 0 {
		client = &prefixConn{Conn: conn, r: io.MultiReader(io.LimitReader(rw.Reader, int64(n)), conn)}
	}
	stop := context.AfterFunc(s.ctx, func() { _ = conn.Close(); _ = out.Close() })
	defer stop()
	upstream.Relay(client, out)
}

// prefixConn replays bytes the HTTP server had already buffered.
type prefixConn struct {
	net.Conn
	r io.Reader
}

func (c *prefixConn) Read(p []byte) (int, error) { return c.r.Read(p) }

func (c *prefixConn) CloseWrite() error {
	if cw, ok := c.Conn.(interface{ CloseWrite() error }); ok {
		return cw.CloseWrite()
	}
	return c.Conn.Close()
}

// limitListener enforces the shared connection budget: connections over the
// budget are closed immediately.
type limitListener struct {
	net.Listener
	lim *upstream.Limiter
}

func (l *limitListener) Accept() (net.Conn, error) {
	for {
		c, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		if !l.lim.TryAcquire() {
			_ = c.Close()
			continue
		}
		return &limitedConn{Conn: c, lim: l.lim}, nil
	}
}

type limitedConn struct {
	net.Conn
	lim      *upstream.Limiter
	released atomic.Bool
}

func (c *limitedConn) Close() error {
	err := c.Conn.Close()
	if c.released.CompareAndSwap(false, true) {
		c.lim.Release()
	}
	return err
}

func (c *limitedConn) CloseWrite() error {
	if cw, ok := c.Conn.(interface{ CloseWrite() error }); ok {
		return cw.CloseWrite()
	}
	return nil
}
