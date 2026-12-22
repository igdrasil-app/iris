package main

import (
	"context"
	"crypto/ed25519"
	"crypto/tls"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/igdrasil-app/iris/relay/internal/client"
	"github.com/igdrasil-app/iris/relay/internal/proto"
	"golang.org/x/crypto/acme/autocert"
)

func main() {
	home, _ := os.UserHomeDir()
	defaultState := filepath.Join(home, "Library", "Application Support", "Iris", "relay")

	serverAddr := flag.String("server", "control.r.igdrasil.app:443", "relay control server address")
	controlHost := flag.String("control", "control.r.igdrasil.app", "TLS SNI hostname for control connection")
	domain := flag.String("domain", "r.igdrasil.app", "base domain for tunnel hostnames")
	target := flag.String("target", "http://127.0.0.1:8788", "local Iris HTTP server URL")
	stateDir := flag.String("state-dir", defaultState, "directory for key and Let's Encrypt cert cache")
	tokenFile := flag.String("token-file", "", "optional file containing enrollment token")
	printURL := flag.Bool("print-url", false, "print the derived https:// origin for this Mac's key, creating the key if missing, and exit")
	expectOrigin := flag.String("expect-origin", "", "refuse to run unless this Mac's derived origin is exactly this")
	exitOnEOF := flag.Bool("exit-on-stdin-eof", false, "exit when stdin closes (the app holds it open while it runs)")
	flag.Parse()

	logger := log.New(os.Stderr, "iris-relay-client: ", log.LstdFlags)

	if err := os.MkdirAll(*stateDir, 0o700); err != nil {
		logger.Fatalf("create state-dir: %v", err)
	}
	keyPath := filepath.Join(*stateDir, "key.json")
	origin := func(priv ed25519.PrivateKey) string {
		pub := priv.Public().(ed25519.PublicKey)
		return fmt.Sprintf("https://%s.%s", proto.Label(pub), strings.ToLower(strings.TrimSpace(*domain)))
	}
	if *printURL {
		priv, err := client.LoadOrCreateKey(keyPath)
		if err != nil {
			logger.Fatalf("load key: %v", err)
		}
		fmt.Println(origin(priv))
		return
	}
	// Running never creates a key: a new key is a new address, which the public address and the assistants signed in
	// to it would not follow.
	priv, err := client.LoadKey(keyPath)
	if errors.Is(err, os.ErrNotExist) {
		logger.Fatalf("no relay key (turn Iris Relay off and on to make one): %v", err)
	} else if err != nil {
		logger.Fatalf("load key: %v", err)
	}
	if *expectOrigin != "" && origin(priv) != *expectOrigin {
		logger.Fatalf("this Mac's relay address is %s, not the public address %s", origin(priv), *expectOrigin)
	}

	targetURL, err := url.Parse(*target)
	if err != nil || (targetURL.Scheme != "http" && targetURL.Scheme != "https") || targetURL.Host == "" {
		logger.Fatalf("invalid --target URL: %q", *target)
	}

	var enrollToken string
	if *tokenFile != "" {
		raw, err := os.ReadFile(*tokenFile)
		if err != nil {
			logger.Fatalf("read token-file: %v", err)
		}
		enrollToken = strings.TrimSpace(string(raw))
	}

	certDir := filepath.Join(*stateDir, "certs")
	if err := os.MkdirAll(certDir, 0o700); err != nil {
		logger.Fatalf("create cert-dir: %v", err)
	}

	// Build a temporary client first to derive the deterministic hostname for autocert HostPolicy.
	var c *client.Client
	mgr := &autocert.Manager{
		Prompt: autocert.AcceptTOS,
		HostPolicy: func(_ context.Context, host string) error {
			if c != nil && strings.EqualFold(host, c.Hostname()) {
				return nil
			}
			return fmt.Errorf("host %q not allowed", host)
		},
		Cache: autocert.DirCache(certDir),
	}
	serveTLS := mgr.TLSConfig()
	serveTLS.MinVersion = tls.VersionTLS12

	c, err = client.New(client.Config{
		ServerAddr:  *serverAddr,
		ControlHost: *controlHost,
		Domain:      *domain,
		TargetURL:   targetURL,
		PrivateKey:  priv,
		EnrollToken: enrollToken,
		ServeTLS:    serveTLS,
		Logger:      logger,
		// Stdout is the app's status: the address on every connect, "disconnected" on every drop.
		OnConnected: func(hostname string) {
			logger.Printf("connected: https://%s -> %s", hostname, targetURL)
			fmt.Printf("https://%s\n", hostname)
		},
		OnDisconnected: func() {
			fmt.Println("disconnected")
		},
	})
	if err != nil {
		logger.Fatalf("init client: %v", err)
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	if *exitOnEOF {
		// The app holds the other end: when it ends, however it ends, so does this helper, never left running.
		go func() {
			_, _ = io.Copy(io.Discard, os.Stdin)
			stop()
		}()
	}

	if err := c.Run(ctx); err != nil {
		var rejected *client.Rejected
		if errors.As(err, &rejected) {
			// The last line, without the log's prefix, is what the app shows.
			logger.Printf("%v", err)
			fmt.Fprintln(os.Stderr, err)
			os.Exit(exitRejected)
		}
		logger.Fatalf("run: %v", err)
	}
}

// exitRejected is the exit status when the relay refused this Mac; the app reads it to show the refusal.
const exitRejected = 3
