package main

import (
	"context"
	"crypto/tls"
	"flag"
	"log"
	"net"
	"os"
	"os/signal"
	"strings"
	"syscall"

	"github.com/igdrasil-app/iris/relay/internal/server"
	"golang.org/x/crypto/acme/autocert"
)

func main() {
	listenAddr := flag.String("listen", ":443", "public TCP listen address")
	domain := flag.String("domain", "r.igdrasil.app", "base domain for tunnel hostnames")
	controlHost := flag.String("control", "control.r.igdrasil.app", "SNI hostname for control connections")
	fallbackAddr := flag.String("fallback", "", "optional TCP fallback for non-relay SNIs (e.g. 127.0.0.1:8443)")
	certDir := flag.String("cert-dir", "/var/lib/iris-relay/certs", "autocert cache directory for control host")
	tokenFile := flag.String("token-file", "", "optional file containing shared enrollment token")
	maxStreams := flag.Int("max-streams", 32, "max concurrent streams per tunnel")
	maxTunnels := flag.Int("max-tunnels", 256, "max concurrent tunnels")
	tlsCert := flag.String("tls-cert", "", "optional static TLS cert file for control host (disables autocert)")
	tlsKey := flag.String("tls-key", "", "optional static TLS key file for control host (disables autocert)")
	flag.Parse()

	logger := log.New(os.Stderr, "iris-relay: ", log.LstdFlags)

	var enrollToken string
	if *tokenFile != "" {
		raw, err := os.ReadFile(*tokenFile)
		if err != nil {
			logger.Fatalf("read token-file: %v", err)
		}
		enrollToken = strings.TrimSpace(string(raw))
		if enrollToken == "" {
			logger.Fatal("token-file is empty")
		}
	}

	var controlTLS *tls.Config
	if *tlsCert != "" || *tlsKey != "" {
		cert, err := tls.LoadX509KeyPair(*tlsCert, *tlsKey)
		if err != nil {
			logger.Fatalf("load static tls keypair: %v", err)
		}
		controlTLS = &tls.Config{
			Certificates: []tls.Certificate{cert},
			MinVersion:   tls.VersionTLS13,
		}
	} else {
		if err := os.MkdirAll(*certDir, 0o700); err != nil {
			logger.Fatalf("create cert-dir: %v", err)
		}
		mgr := &autocert.Manager{
			Prompt:     autocert.AcceptTOS,
			HostPolicy: autocert.HostWhitelist(*controlHost),
			Cache:      autocert.DirCache(*certDir),
		}
		controlTLS = mgr.TLSConfig()
		controlTLS.MinVersion = tls.VersionTLS12
	}

	srv, err := server.New(server.Config{
		Domain:       *domain,
		ControlHost:  *controlHost,
		FallbackAddr: *fallbackAddr,
		ControlTLS:   controlTLS,
		EnrollToken:  enrollToken,
		MaxStreams:   *maxStreams,
		MaxTunnels:   *maxTunnels,
		Logger:       logger,
	})
	if err != nil {
		logger.Fatalf("init server: %v", err)
	}

	ln, err := net.Listen("tcp", *listenAddr)
	if err != nil {
		logger.Fatalf("listen %s: %v", *listenAddr, err)
	}
	logger.Printf("listening on %s (control=%s domain=*.%s fallback=%s)",
		*listenAddr, *controlHost, *domain, *fallbackAddr)

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	if err := srv.Serve(ctx, ln); err != nil {
		logger.Fatalf("serve: %v", err)
	}
	logger.Printf("stopped")
}
