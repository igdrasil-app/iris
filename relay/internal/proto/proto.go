package proto

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base32"
	"errors"
	"io"
	"net"
	"strings"
	"sync"
	"time"
)

const (
	Version           = 1
	MaxClientHello    = 16 * 1024
	LabelLength       = 16
	MaxHandshakeBytes = 4096
)

var labelEncoding = base32.StdEncoding.WithPadding(base32.NoPadding)

// Label derives the permanent 16-character lowercase base32 subdomain label (80 bits)
// from an Ed25519 public key.
func Label(pub ed25519.PublicKey) string {
	sum := sha256.Sum256(pub)
	return strings.ToLower(labelEncoding.EncodeToString(sum[:10]))
}

// IsValidLabel reports whether s is a 16-character lowercase RFC 4648 base32 label.
func IsValidLabel(s string) bool {
	if len(s) != LabelLength {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= 'a' && c <= 'z') || (c >= '2' && c <= '7')) {
			return false
		}
	}
	return true
}

// SigningPayload is the exact byte sequence the client signs with Ed25519.
func SigningPayload(nonce, hostname string) []byte {
	return []byte("iris-relay-v1\n" + nonce + "\n" + hostname)
}

type Challenge struct {
	V     int    `json:"v"`
	Nonce string `json:"nonce"`
}

type AuthRequest struct {
	V     int    `json:"v"`
	Pub   []byte `json:"pub"`
	Sig   []byte `json:"sig"`
	Token string `json:"token,omitempty"`
}

// Refusals a client is told instead of OK.
const (
	ErrInUse      = "in use by another connection with this key"
	ErrAtCapacity = "the relay is at capacity"
)

type AuthResponse struct {
	OK       bool   `json:"ok"`
	Hostname string `json:"hostname,omitempty"`
	Error    string `json:"error,omitempty"`
}

// ReadLine reads one handshake line byte by byte, never past its newline, so the bytes after it stay on the
// connection for the multiplexer.
func ReadLine(r io.Reader) ([]byte, error) {
	var line []byte
	b := make([]byte, 1)
	for len(line) < MaxHandshakeBytes {
		if _, err := io.ReadFull(r, b); err != nil {
			return nil, err
		}
		if b[0] == '\n' {
			return line, nil
		}
		line = append(line, b[0])
	}
	return nil, errors.New("handshake line too long")
}

// PeekClientHello reads the initial TLS ClientHello without consuming the underlying
// connection for the downstream TLS terminator. Returns lowercased SNI and all peeked bytes.
func PeekClientHello(conn net.Conn, timeout time.Duration) (string, []byte, error) {
	if timeout > 0 {
		_ = conn.SetReadDeadline(time.Now().Add(timeout))
		defer func() { _ = conn.SetReadDeadline(time.Time{}) }()
	}
	var buf bytes.Buffer
	rc := &readOnlyConn{r: io.TeeReader(io.LimitReader(conn, MaxClientHello), &buf)}
	var hello *tls.ClientHelloInfo
	errStop := errors.New("stop-handshake")
	tlsConn := tls.Server(rc, &tls.Config{
		GetConfigForClient: func(chi *tls.ClientHelloInfo) (*tls.Config, error) {
			hello = chi
			return nil, errStop
		},
	})
	_ = tlsConn.Handshake()
	if hello == nil {
		return "", buf.Bytes(), errors.New("not a TLS ClientHello")
	}
	return strings.ToLower(hello.ServerName), buf.Bytes(), nil
}

// PrefixConn replays peeked bytes before reading from the wrapped net.Conn.
type PrefixConn struct {
	net.Conn
	r io.Reader
}

func NewPrefixConn(conn net.Conn, prefix []byte) *PrefixConn {
	return &PrefixConn{
		Conn: conn,
		r:    io.MultiReader(bytes.NewReader(prefix), conn),
	}
}

func (c *PrefixConn) Read(p []byte) (int, error) {
	return c.r.Read(p)
}

func (c *PrefixConn) CloseWrite() error {
	if cw, ok := c.Conn.(interface{ CloseWrite() error }); ok {
		return cw.CloseWrite()
	}
	return nil
}

// Pipe bidirectionally copies raw bytes between a and b, propagating half-closes cleanly.
func Pipe(a, b net.Conn) {
	var wg sync.WaitGroup
	wg.Add(2)
	copyHalf := func(dst, src net.Conn) {
		defer wg.Done()
		_, _ = io.Copy(dst, src)
		if cw, ok := dst.(interface{ CloseWrite() error }); ok {
			_ = cw.CloseWrite()
		} else {
			_ = dst.SetReadDeadline(time.Now().Add(2 * time.Second))
		}
	}
	go copyHalf(a, b)
	go copyHalf(b, a)
	wg.Wait()
	_ = a.Close()
	_ = b.Close()
}

type readOnlyConn struct {
	r io.Reader
}

func (c *readOnlyConn) Read(p []byte) (int, error)         { return c.r.Read(p) }
func (c *readOnlyConn) Write(p []byte) (int, error)        { return 0, io.ErrClosedPipe }
func (c *readOnlyConn) Close() error                       { return nil }
func (c *readOnlyConn) LocalAddr() net.Addr                { return dummyAddr("local") }
func (c *readOnlyConn) RemoteAddr() net.Addr               { return dummyAddr("remote") }
func (c *readOnlyConn) SetDeadline(t time.Time) error      { return nil }
func (c *readOnlyConn) SetReadDeadline(t time.Time) error  { return nil }
func (c *readOnlyConn) SetWriteDeadline(t time.Time) error { return nil }

type dummyAddr string

func (d dummyAddr) Network() string { return string(d) }
func (d dummyAddr) String() string  { return string(d) }
