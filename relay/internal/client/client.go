package client

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"path/filepath"
	"time"

	"github.com/hashicorp/yamux"
	"github.com/igdrasil-app/iris/relay/internal/proto"
)

type Config struct {
	ServerAddr  string   // e.g. "control.r.igdrasil.app:443"
	ControlHost string   // TLS SNI for control connection, e.g. "control.r.igdrasil.app"
	Domain      string   // e.g. "r.igdrasil.app"
	TargetURL   *url.URL // e.g. http://127.0.0.1:8788
	PrivateKey  ed25519.PrivateKey
	EnrollToken string
	DialTLS     *tls.Config // optional TLS config for dialing control server (nil = system roots)
	ServeTLS    *tls.Config // TLS config terminating public traffic locally (e.g. autocert.Manager.TLSConfig())
	Logger      *log.Logger
	OnConnected func(hostname string)
	// OnDisconnected is called after every attempt that ends, connected or not, before waiting to try again.
	OnDisconnected func()
}

// Rejected is the relay's refusal of this client (a bad token, the key in use by another connection, the relay at
// capacity): Run returns it instead of trying again.
type Rejected struct{ Reason string }

func (r *Rejected) Error() string { return "rejected by the relay: " + r.Reason }

type Client struct {
	cfg      Config
	hostname string
	proxy    *httputil.ReverseProxy
}

func New(cfg Config) (*Client, error) {
	if cfg.ServerAddr == "" || cfg.ControlHost == "" || cfg.Domain == "" {
		return nil, errors.New("server, control host, and domain are required")
	}
	if cfg.TargetURL == nil {
		return nil, errors.New("target URL is required")
	}
	if len(cfg.PrivateKey) != ed25519.PrivateKeySize {
		return nil, errors.New("invalid Ed25519 private key")
	}
	if cfg.ServeTLS == nil {
		return nil, errors.New("serve TLS config is required")
	}
	if cfg.Logger == nil {
		cfg.Logger = log.New(io.Discard, "", 0)
	}
	pub := cfg.PrivateKey.Public().(ed25519.PublicKey)
	hostname := proto.Label(pub) + "." + cfg.Domain

	proxy := httputil.NewSingleHostReverseProxy(cfg.TargetURL)
	proxy.FlushInterval = -1
	proxy.Transport = &http.Transport{
		DialContext: (&net.Dialer{
			Timeout: 5 * time.Second,
		}).DialContext,
		ResponseHeaderTimeout: 65 * time.Second,
		MaxIdleConns:          16,
		IdleConnTimeout:       30 * time.Second,
	}
	proxy.ErrorLog = log.New(io.Discard, "", 0)

	return &Client{
		cfg:      cfg,
		hostname: hostname,
		proxy:    proxy,
	}, nil
}

func (c *Client) Hostname() string { return c.hostname }

// Run maintains the control tunnel until ctx is cancelled, reconnecting with backoff.
func (c *Client) Run(ctx context.Context) error {
	backoffs := []time.Duration{time.Second, 2 * time.Second, 5 * time.Second, 15 * time.Second}
	attempt := 0
	for {
		if ctx.Err() != nil {
			return nil
		}
		started := time.Now()
		err := c.runOnce(ctx)
		if ctx.Err() != nil {
			return nil
		}
		// A refusal is the relay's answer, not a network fault: retrying at once changes nothing.
		var rejected *Rejected
		if errors.As(err, &rejected) {
			return err
		}
		if c.cfg.OnDisconnected != nil {
			c.cfg.OnDisconnected()
		}
		if time.Since(started) > 30*time.Second {
			attempt = 0
		}
		wait := backoffs[min(attempt, len(backoffs)-1)]
		attempt++
		c.cfg.Logger.Printf("tunnel ended (%v); reconnecting in %s", err, wait)
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(wait):
		}
	}
}

func (c *Client) runOnce(ctx context.Context) error {
	// This attempt's own context: whatever ends it also ends its shutdown goroutine, server and session.
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	dialTLS := &tls.Config{
		ServerName: c.cfg.ControlHost,
		MinVersion: tls.VersionTLS12,
	}
	if c.cfg.DialTLS != nil {
		dialTLS = c.cfg.DialTLS.Clone()
		if dialTLS.ServerName == "" {
			dialTLS.ServerName = c.cfg.ControlHost
		}
	}
	dialer := &tls.Dialer{
		NetDialer: &net.Dialer{Timeout: 10 * time.Second},
		Config:    dialTLS,
	}
	rawConn, err := dialer.DialContext(ctx, "tcp", c.cfg.ServerAddr)
	if err != nil {
		return fmt.Errorf("dial control: %w", err)
	}

	if err := c.authenticate(rawConn); err != nil {
		_ = rawConn.Close()
		var rejected *Rejected
		if errors.As(err, &rejected) {
			return err
		}
		return fmt.Errorf("auth: %w", err)
	}

	ycfg := yamux.DefaultConfig()
	ycfg.EnableKeepAlive = true
	ycfg.KeepAliveInterval = 20 * time.Second
	ycfg.ConnectionWriteTimeout = 10 * time.Second
	ycfg.LogOutput = io.Discard

	session, err := yamux.Client(rawConn, ycfg)
	if err != nil {
		_ = rawConn.Close()
		return fmt.Errorf("yamux: %w", err)
	}
	defer func() { _ = session.Close() }()

	if c.cfg.OnConnected != nil {
		c.cfg.OnConnected(c.hostname)
	}

	httpSrv := &http.Server{
		Handler:           c.proxy,
		TLSConfig:         c.cfg.ServeTLS.Clone(),
		ReadHeaderTimeout: 30 * time.Second,
		IdleTimeout:       120 * time.Second,
		ErrorLog:          log.New(io.Discard, "", 0),
	}

	go func() {
		<-ctx.Done()
		shutCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = httpSrv.Shutdown(shutCtx)
		_ = session.Close()
	}()

	err = httpSrv.ServeTLS(session, "", "")
	if errors.Is(err, http.ErrServerClosed) || errors.Is(err, yamux.ErrSessionShutdown) || ctx.Err() != nil {
		return nil
	}
	return err
}

func (c *Client) authenticate(conn net.Conn) error {
	_ = conn.SetDeadline(time.Now().Add(15 * time.Second))
	defer func() { _ = conn.SetDeadline(time.Time{}) }()

	line, err := proto.ReadLine(conn)
	if err != nil {
		return fmt.Errorf("read challenge: %w", err)
	}
	var ch proto.Challenge
	if err := json.Unmarshal(line, &ch); err != nil {
		return fmt.Errorf("parse challenge: %w", err)
	}
	if ch.V != proto.Version || len(ch.Nonce) < 32 {
		return errors.New("invalid challenge from server")
	}

	pub := c.cfg.PrivateKey.Public().(ed25519.PublicKey)
	sig := ed25519.Sign(c.cfg.PrivateKey, proto.SigningPayload(ch.Nonce, c.hostname))

	req := proto.AuthRequest{
		V:     proto.Version,
		Pub:   pub,
		Sig:   sig,
		Token: c.cfg.EnrollToken,
	}
	if err := json.NewEncoder(conn).Encode(req); err != nil {
		return fmt.Errorf("write auth: %w", err)
	}

	respLine, err := proto.ReadLine(conn)
	if err != nil {
		return fmt.Errorf("read auth response: %w", err)
	}
	var resp proto.AuthResponse
	if err := json.Unmarshal(respLine, &resp); err != nil {
		return fmt.Errorf("parse auth response: %w", err)
	}
	if !resp.OK {
		return &Rejected{Reason: resp.Error}
	}
	if resp.Hostname != c.hostname {
		return fmt.Errorf("server assigned unexpected hostname %q", resp.Hostname)
	}
	return nil
}

type storedKey struct {
	V    int    `json:"v"`
	Seed []byte `json:"seed"`
}

// LoadKey loads the Ed25519 key at path and never creates one: a missing key would be a new address.
func LoadKey(path string) (ed25519.PrivateKey, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var sk storedKey
	if err := json.Unmarshal(raw, &sk); err != nil || sk.V != 1 || len(sk.Seed) != ed25519.SeedSize {
		return nil, fmt.Errorf("corrupt key file %s", path)
	}
	return ed25519.NewKeyFromSeed(sk.Seed), nil
}

// LoadOrCreateKey loads an Ed25519 key from path, creating one (0600) if missing.
func LoadOrCreateKey(path string) (ed25519.PrivateKey, error) {
	if key, err := LoadKey(path); err == nil || !errors.Is(err, os.ErrNotExist) {
		return key, err
	}

	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, err
	}
	var seed [ed25519.SeedSize]byte
	if _, err := rand.Read(seed[:]); err != nil {
		return nil, err
	}
	data, err := json.Marshal(storedKey{V: 1, Seed: seed[:]})
	if err != nil {
		return nil, err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return nil, err
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return nil, err
	}
	return ed25519.NewKeyFromSeed(seed[:]), nil
}
