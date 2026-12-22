package server_test

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"encoding/json"
	"errors"
	"net"
	"net/url"
	"testing"
	"time"

	"github.com/igdrasil-app/iris/relay/internal/client"
	"github.com/igdrasil-app/iris/relay/internal/proto"
	"github.com/igdrasil-app/iris/relay/internal/server"
)

// A second live client with the same key is refused, not let in to evict the first (two would take turns forever),
// and a new key while the relay is full is refused before OK: neither is told it is connected, and both stop.
func TestRefusesKeyInUseAndCapacityBeforeOK(t *testing.T) {
	const domain, controlHost = "r.igdrasil.app", "control.r.igdrasil.app"
	ctrlCert, ctrlPool := selfSignedCert(t, controlHost)
	srv, err := server.New(server.Config{
		Domain:      domain,
		ControlHost: controlHost,
		ControlTLS:  &tls.Config{Certificates: []tls.Certificate{ctrlCert}, MinVersion: tls.VersionTLS13},
		MaxTunnels:  1,
	})
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() { _ = srv.Serve(ctx, ln) }()

	target, _ := url.Parse("http://127.0.0.1:1")
	start := func(priv ed25519.PrivateKey) (connected chan struct{}, done chan error) {
		connected, done = make(chan struct{}, 4), make(chan error, 1)
		host := proto.Label(priv.Public().(ed25519.PublicKey)) + "." + domain
		cert, _ := selfSignedCert(t, host)
		cli, err := client.New(client.Config{
			ServerAddr:  ln.Addr().String(),
			ControlHost: controlHost,
			Domain:      domain,
			TargetURL:   target,
			PrivateKey:  priv,
			DialTLS:     &tls.Config{ServerName: controlHost, RootCAs: ctrlPool},
			ServeTLS:    &tls.Config{Certificates: []tls.Certificate{cert}},
			OnConnected: func(string) { connected <- struct{}{} },
		})
		if err != nil {
			t.Fatal(err)
		}
		go func() { done <- cli.Run(ctx) }()
		return connected, done
	}
	key := func() ed25519.PrivateKey {
		_, priv, err := ed25519.GenerateKey(rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		return priv
	}
	refused := func(name string, connected chan struct{}, done chan error, want string) {
		t.Helper()
		select {
		case err := <-done:
			var rejected *client.Rejected
			if !errors.As(err, &rejected) || rejected.Reason != want {
				t.Fatalf("%s: Run = %v, want refusal %q", name, err, want)
			}
		case <-time.After(10 * time.Second):
			t.Fatalf("%s: not refused", name)
		}
		if len(connected) != 0 {
			t.Fatalf("%s: told it was connected", name)
		}
	}

	first := key()
	connected, _ := start(first)
	select {
	case <-connected:
	case <-time.After(5 * time.Second):
		t.Fatal("first client did not connect")
	}

	twinConnected, twinDone := start(first)
	refused("same key", twinConnected, twinDone, proto.ErrInUse)

	otherConnected, otherDone := start(key())
	refused("relay full", otherConnected, otherDone, proto.ErrAtCapacity)

	if len(connected) != 0 {
		t.Fatal("the first client was disconnected and connected again")
	}
}

// A reconnect whose old session no longer answers (the network changed under it: nothing closed, nothing arrives)
// replaces it once the ping times out, rather than being refused as in use.
func TestReplacesSilentSessionWithSameKey(t *testing.T) {
	const domain, controlHost = "r.igdrasil.app", "control.r.igdrasil.app"
	ctrlCert, ctrlPool := selfSignedCert(t, controlHost)
	srv, err := server.New(server.Config{
		Domain:      domain,
		ControlHost: controlHost,
		ControlTLS:  &tls.Config{Certificates: []tls.Certificate{ctrlCert}, MinVersion: tls.VersionTLS13},
	})
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() { _ = srv.Serve(ctx, ln) }()

	// The first client reaches the relay through a forwarder that can go silent without closing anything.
	silent := make(chan struct{})
	fwd, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer fwd.Close()
	forward := func(dst, src net.Conn) {
		buf := make([]byte, 32*1024)
		for {
			n, err := src.Read(buf)
			select {
			case <-silent:
				<-ctx.Done()
				return
			default:
			}
			if n > 0 {
				_, _ = dst.Write(buf[:n])
			}
			if err != nil {
				return
			}
		}
	}
	go func() {
		for {
			in, err := fwd.Accept()
			if err != nil {
				return
			}
			out, err := net.Dial("tcp", ln.Addr().String())
			if err != nil {
				_ = in.Close()
				continue
			}
			go forward(out, in)
			go forward(in, out)
		}
	}()

	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	host := proto.Label(priv.Public().(ed25519.PublicKey)) + "." + domain
	cert, _ := selfSignedCert(t, host)
	target, _ := url.Parse("http://127.0.0.1:1")
	start := func(addr string) chan struct{} {
		connected := make(chan struct{}, 4)
		cli, err := client.New(client.Config{
			ServerAddr:  addr,
			ControlHost: controlHost,
			Domain:      domain,
			TargetURL:   target,
			PrivateKey:  priv,
			DialTLS:     &tls.Config{ServerName: controlHost, RootCAs: ctrlPool},
			ServeTLS:    &tls.Config{Certificates: []tls.Certificate{cert}},
			OnConnected: func(string) { connected <- struct{}{} },
		})
		if err != nil {
			t.Fatal(err)
		}
		go func() { _ = cli.Run(ctx) }()
		return connected
	}

	first := start(fwd.Addr().String())
	select {
	case <-first:
	case <-time.After(5 * time.Second):
		t.Fatal("first client did not connect")
	}
	close(silent)

	second := start(ln.Addr().String())

	// While that reconnect is being decided (its ping of the silent session takes up to 5 s), another attempt with
	// the key is closed without an answer, never refused: it may be the same client trying again.
	time.Sleep(time.Second)
	conn, err := tls.Dial("tcp", ln.Addr().String(), &tls.Config{ServerName: controlHost, RootCAs: ctrlPool})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	line, err := proto.ReadLine(conn)
	if err != nil {
		t.Fatal(err)
	}
	var ch proto.Challenge
	if err := json.Unmarshal(line, &ch); err != nil {
		t.Fatal(err)
	}
	if err := json.NewEncoder(conn).Encode(proto.AuthRequest{
		V:   proto.Version,
		Pub: priv.Public().(ed25519.PublicKey),
		Sig: ed25519.Sign(priv, proto.SigningPayload(ch.Nonce, host)),
	}); err != nil {
		t.Fatal(err)
	}
	answer, err := proto.ReadLine(conn)
	if err == nil {
		t.Fatalf("an attempt while another is decided got an answer: %s", answer)
	}
	var timeout net.Error
	if errors.As(err, &timeout) && timeout.Timeout() {
		t.Fatal("an attempt while another is decided was left hanging, not closed")
	}

	select {
	case <-second:
	case <-time.After(10 * time.Second):
		t.Fatal("a reconnect over a silent session was not let in")
	}
}
