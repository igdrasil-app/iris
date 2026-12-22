package server

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/subtle"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net"
	"strings"
	"sync"
	"time"

	"github.com/hashicorp/yamux"
	"github.com/igdrasil-app/iris/relay/internal/proto"
	"golang.org/x/crypto/acme"
)

type Config struct {
	Domain       string      // e.g. "r.igdrasil.app"
	ControlHost  string      // e.g. "control.r.igdrasil.app"
	FallbackAddr string      // optional, e.g. "127.0.0.1:8443" (Caddy)
	ControlTLS   *tls.Config // terminates TLS only for ControlHost
	EnrollToken  string      // optional shared secret required on control auth
	MaxStreams   int         // concurrent streams per tunnel (default 32)
	MaxTunnels   int         // concurrent tunnels total (default 256)
	Logger       *log.Logger
}

type tunnel struct {
	session *yamux.Session
	sem     chan struct{}
}

type Server struct {
	cfg     Config
	suffix  string
	mu      sync.RWMutex
	tunnels map[string]*tunnel
	// pending holds the hostnames between their check and registration, each true when it holds a reserved slot;
	// reserved counts those. A new key holds one from its check; a reconnect from when its old tunnel goes, so the
	// slot it had is never given to a new key in between.
	pending  map[string]bool
	reserved int
}

func New(cfg Config) (*Server, error) {
	cfg.Domain = strings.ToLower(strings.TrimSpace(cfg.Domain))
	cfg.ControlHost = strings.ToLower(strings.TrimSpace(cfg.ControlHost))
	if cfg.Domain == "" || cfg.ControlHost == "" {
		return nil, errors.New("domain and control host are required")
	}
	if cfg.ControlTLS == nil {
		return nil, errors.New("control TLS config is required")
	}
	if cfg.MaxStreams <= 0 {
		cfg.MaxStreams = 32
	}
	if cfg.MaxTunnels <= 0 {
		cfg.MaxTunnels = 256
	}
	if cfg.Logger == nil {
		cfg.Logger = log.New(io.Discard, "", 0)
	}
	return &Server{
		cfg:     cfg,
		suffix:  "." + cfg.Domain,
		tunnels: make(map[string]*tunnel),
		pending: make(map[string]bool),
	}, nil
}

// Serve accepts public TCP connections on ln until ctx is cancelled or ln is closed.
func (s *Server) Serve(ctx context.Context, ln net.Listener) error {
	go func() {
		<-ctx.Done()
		_ = ln.Close()
		s.closeAll()
	}()
	for {
		conn, err := ln.Accept()
		if err != nil {
			if ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				return nil
			}
			continue
		}
		go s.handleConn(conn)
	}
}

func (s *Server) closeAll() {
	s.mu.Lock()
	defer s.mu.Unlock()
	for host, t := range s.tunnels {
		_ = t.session.Close()
		delete(s.tunnels, host)
	}
}

func (s *Server) handleConn(conn net.Conn) {
	serverName, peeked, err := proto.PeekClientHello(conn, 5*time.Second)
	if err != nil {
		_ = conn.Close()
		return
	}
	wrapped := proto.NewPrefixConn(conn, peeked)

	if serverName == s.cfg.ControlHost {
		s.handleControl(wrapped)
		return
	}

	if strings.HasSuffix(serverName, s.suffix) {
		label := strings.TrimSuffix(serverName, s.suffix)
		if proto.IsValidLabel(label) {
			s.handleTunnelPassthrough(wrapped, serverName)
			return
		}
		// Any other subdomain under Domain (not control, not a valid tunnel label) is closed.
		_ = wrapped.Close()
		return
	}

	if s.cfg.FallbackAddr != "" {
		s.handleFallback(wrapped)
		return
	}
	_ = wrapped.Close()
}

func (s *Server) handleFallback(conn net.Conn) {
	backend, err := net.DialTimeout("tcp", s.cfg.FallbackAddr, 5*time.Second)
	if err != nil {
		_ = conn.Close()
		return
	}
	proto.Pipe(conn, backend)
}

func (s *Server) handleTunnelPassthrough(conn net.Conn, host string) {
	s.mu.RLock()
	t := s.tunnels[host]
	s.mu.RUnlock()
	if t == nil {
		_ = conn.Close()
		return
	}
	select {
	case t.sem <- struct{}{}:
		defer func() { <-t.sem }()
	default:
		_ = conn.Close()
		return
	}
	stream, err := t.session.OpenStream()
	if err != nil {
		_ = conn.Close()
		return
	}
	proto.Pipe(conn, stream)
}

func (s *Server) handleControl(conn net.Conn) {
	tlsConn := tls.Server(conn, s.cfg.ControlTLS)
	_ = tlsConn.SetDeadline(time.Now().Add(15 * time.Second))
	if err := tlsConn.Handshake(); err != nil {
		_ = tlsConn.Close()
		return
	}
	// Let's Encrypt TLS-ALPN-01 challenge completes during the handshake itself.
	if tlsConn.ConnectionState().NegotiatedProtocol == acme.ALPNProto {
		_ = tlsConn.Close()
		return
	}

	enc := json.NewEncoder(tlsConn)
	hostname, err := s.authenticate(tlsConn, enc)
	if err != nil {
		_ = tlsConn.Close()
		return
	}

	// Decided before OK, so a client told OK really holds the tunnel. A second live client with the same key (a Mac
	// restored from another's backup, a helper left running) is refused rather than evicting the first, which would
	// make the two take turns forever; one whose old session no longer answers is a reconnect and replaces it. The
	// hostname, and a slot for a new key, are reserved under the lock from here until the tunnel is registered, so
	// two attempts at once can neither both be told OK for one key nor together go over MaxTunnels.
	s.mu.Lock()
	if _, deciding := s.pending[hostname]; deciding {
		// Another attempt with this key is being decided, most likely this client's own earlier one: closed without an
		// answer, so the client tries again after its usual wait rather than taking it as a refusal.
		s.mu.Unlock()
		_ = tlsConn.Close()
		return
	}
	old := s.tunnels[hostname]
	takesSlot := old == nil
	if takesSlot && len(s.tunnels)+s.reserved >= s.cfg.MaxTunnels {
		s.mu.Unlock()
		s.refuse(enc, tlsConn, hostname, proto.ErrAtCapacity)
		return
	}
	s.pending[hostname] = takesSlot
	if takesSlot {
		s.reserved++
	}
	s.mu.Unlock()
	registered := false
	defer func() {
		if !registered {
			s.mu.Lock()
			s.release(hostname)
			s.mu.Unlock()
		}
	}()

	if old != nil && alive(old.session) {
		s.refuse(enc, tlsConn, hostname, proto.ErrInUse)
		return
	}
	if err := enc.Encode(proto.AuthResponse{OK: true, Hostname: hostname}); err != nil {
		_ = tlsConn.Close()
		return
	}
	_ = tlsConn.SetDeadline(time.Time{})

	ycfg := yamux.DefaultConfig()
	ycfg.EnableKeepAlive = true
	ycfg.KeepAliveInterval = 20 * time.Second
	ycfg.ConnectionWriteTimeout = 10 * time.Second
	ycfg.LogOutput = io.Discard

	session, err := yamux.Server(tlsConn, ycfg)
	if err != nil {
		_ = tlsConn.Close()
		return
	}
	// Streams are opened by the server only; one a client opens is closed at once, so it cannot hold memory here.
	go func() {
		for {
			stream, err := session.AcceptStream()
			if err != nil {
				return
			}
			_ = stream.Close()
		}
	}()

	t := &tunnel{
		session: session,
		sem:     make(chan struct{}, s.cfg.MaxStreams),
	}

	s.mu.Lock()
	old = s.tunnels[hostname]
	s.tunnels[hostname] = t
	s.release(hostname)
	registered = true
	s.mu.Unlock()
	if old != nil {
		_ = old.session.Close()
	}

	s.cfg.Logger.Printf("tunnel connected: %s", hostname)
	<-session.CloseChan()

	s.mu.Lock()
	if s.tunnels[hostname] == t {
		delete(s.tunnels, hostname)
		s.keepSlotForReconnect(hostname)
	}
	s.mu.Unlock()
	_ = session.Close()
	s.cfg.Logger.Printf("tunnel disconnected: %s", hostname)
}

// release ends a reservation; the caller holds s.mu.
func (s *Server) release(hostname string) {
	if s.pending[hostname] {
		s.reserved--
	}
	delete(s.pending, hostname)
}

// keepSlotForReconnect gives a reconnect being decided the slot of its old tunnel, just removed; the caller holds s.mu.
func (s *Server) keepSlotForReconnect(hostname string) {
	if holds, deciding := s.pending[hostname]; deciding && !holds {
		s.pending[hostname] = true
		s.reserved++
	}
}

func (s *Server) refuse(enc *json.Encoder, conn net.Conn, hostname, reason string) {
	_ = enc.Encode(proto.AuthResponse{OK: false, Error: reason})
	_ = conn.Close()
	s.cfg.Logger.Printf("tunnel refused: %s: %s", hostname, reason)
}

// alive reports whether a session still answers a ping within a few seconds.
func alive(session *yamux.Session) bool {
	if session.IsClosed() {
		return false
	}
	answered := make(chan bool, 1)
	go func() {
		_, err := session.Ping()
		answered <- err == nil
	}()
	select {
	case ok := <-answered:
		return ok
	case <-time.After(5 * time.Second):
		return false
	}
}

// authenticate checks the client's key and signature and returns its hostname; the caller sends OK or a refusal.
func (s *Server) authenticate(conn net.Conn, enc *json.Encoder) (string, error) {
	var nonceBytes [32]byte
	if _, err := rand.Read(nonceBytes[:]); err != nil {
		return "", err
	}
	nonce := hex.EncodeToString(nonceBytes[:])

	if err := enc.Encode(proto.Challenge{V: proto.Version, Nonce: nonce}); err != nil {
		return "", err
	}

	line, err := proto.ReadLine(conn)
	if err != nil {
		return "", err
	}
	var req proto.AuthRequest
	if err := json.Unmarshal(line, &req); err != nil {
		_ = enc.Encode(proto.AuthResponse{OK: false, Error: "invalid request"})
		return "", err
	}
	if req.V != proto.Version {
		_ = enc.Encode(proto.AuthResponse{OK: false, Error: "unsupported version"})
		return "", errors.New("unsupported version")
	}
	if s.cfg.EnrollToken != "" {
		if subtle.ConstantTimeCompare([]byte(req.Token), []byte(s.cfg.EnrollToken)) != 1 {
			_ = enc.Encode(proto.AuthResponse{OK: false, Error: "unauthorized"})
			return "", errors.New("bad enrollment token")
		}
	}
	if len(req.Pub) != ed25519.PublicKeySize || len(req.Sig) != ed25519.SignatureSize {
		_ = enc.Encode(proto.AuthResponse{OK: false, Error: "invalid key or signature"})
		return "", errors.New("invalid key or signature")
	}
	pub := ed25519.PublicKey(req.Pub)
	hostname := proto.Label(pub) + s.suffix
	if !ed25519.Verify(pub, proto.SigningPayload(nonce, hostname), req.Sig) {
		_ = enc.Encode(proto.AuthResponse{OK: false, Error: "signature verification failed"})
		return "", errors.New("signature verification failed")
	}
	return hostname, nil
}
