package server_test

import (
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
	"time"

	"github.com/igdrasil-app/iris/relay/internal/client"
	"github.com/igdrasil-app/iris/relay/internal/proto"
	"github.com/igdrasil-app/iris/relay/internal/server"
)

func selfSignedCert(t *testing.T, dnsName string) (tls.Certificate, *x509.CertPool) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: dnsName},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		IsCA:                  true,
		DNSNames:              []string{dnsName},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	pool := x509.NewCertPool()
	pool.AddCert(cert)
	return tls.Certificate{
		Certificate: [][]byte{der},
		PrivateKey:  key,
		Leaf:        cert,
	}, pool
}

func TestEndToEndZeroKnowledgeAndFallback(t *testing.T) {
	const (
		domain      = "r.igdrasil.app"
		controlHost = "control.r.igdrasil.app"
		fallbackSNI = "relay.igdrasil.app"
		token       = "test-secret-token-123456"
	)

	// 1. Local Iris stand-in backend.
	var gotOrigin, gotAuth, gotProto string
	irisBackend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotOrigin = r.Header.Get("Origin")
		gotAuth = r.Header.Get("Authorization")
		gotProto = r.Header.Get("Mcp-Protocol-Version")
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"ok":true}`)
	}))
	defer irisBackend.Close()

	// 2. Fallback HTTPS backend (Caddy stand-in for relay.igdrasil.app).
	fbCert, fbPool := selfSignedCert(t, fallbackSNI)
	fbLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	fbSrv := &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.WriteString(w, "caddy-fallback-ok")
		}),
		TLSConfig: &tls.Config{Certificates: []tls.Certificate{fbCert}},
	}
	go func() { _ = fbSrv.ServeTLS(fbLn, "", "") }()
	defer fbSrv.Close()

	// 3. Relay server (holds ONLY controlHost cert; zero user certs!).
	ctrlCert, ctrlPool := selfSignedCert(t, controlHost)
	srv, err := server.New(server.Config{
		Domain:       domain,
		ControlHost:  controlHost,
		FallbackAddr: fbLn.Addr().String(),
		ControlTLS:   &tls.Config{Certificates: []tls.Certificate{ctrlCert}, MinVersion: tls.VersionTLS13},
		EnrollToken:  token,
	})
	if err != nil {
		t.Fatal(err)
	}
	pubLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() { _ = srv.Serve(ctx, pubLn) }()

	// 4. Mac relay client with Ed25519 key + its own local TLS cert.
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	wantHost := proto.Label(pub) + "." + domain
	userCert, userPool := selfSignedCert(t, wantHost)
	targetURL, _ := url.Parse(irisBackend.URL)

	connected := make(chan string, 1)
	cli, err := client.New(client.Config{
		ServerAddr:  pubLn.Addr().String(),
		ControlHost: controlHost,
		Domain:      domain,
		TargetURL:   targetURL,
		PrivateKey:  priv,
		EnrollToken: token,
		DialTLS:     &tls.Config{ServerName: controlHost, RootCAs: ctrlPool},
		ServeTLS:    &tls.Config{Certificates: []tls.Certificate{userCert}, NextProtos: []string{"h2", "http/1.1"}},
		OnConnected: func(h string) {
			select {
			case connected <- h:
			default:
			}
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = cli.Run(ctx) }()

	select {
	case h := <-connected:
		if h != wantHost {
			t.Fatalf("connected host = %q, want %q", h, wantHost)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for tunnel connection")
	}

	// 5. Public HTTPS request to user's tunnel hostname through relay-server.
	// Trusts ONLY userPool (not ctrlPool), proving TLS terminated on the Mac client!
	httpClient := &http.Client{
		Transport: &http.Transport{
			ForceAttemptHTTP2: true,
			TLSClientConfig:   &tls.Config{ServerName: wantHost, RootCAs: userPool},
			DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, network, pubLn.Addr().String())
			},
		},
	}
	req, _ := http.NewRequest("POST", "https://"+wantHost+"/mcp", nil)
	req.Header.Set("Origin", "https://"+wantHost)
	req.Header.Set("Authorization", "Bearer iris_at_test")
	req.Header.Set("Mcp-Protocol-Version", "2025-11-25")

	resp, err := httpClient.Do(req)
	if err != nil {
		t.Fatalf("tunnel request failed: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if resp.StatusCode != 200 || string(body) != `{"ok":true}` {
		t.Fatalf("unexpected response: status=%d body=%q", resp.StatusCode, body)
	}
	if resp.ProtoMajor != 2 {
		t.Fatalf("expected HTTP/2 end-to-end, got %s", resp.Proto)
	}
	if gotOrigin != "https://"+wantHost || gotAuth != "Bearer iris_at_test" || gotProto != "2025-11-25" {
		t.Fatalf("headers not preserved: origin=%q auth=%q proto=%q", gotOrigin, gotAuth, gotProto)
	}

	// 6. Fallback SNI (relay.igdrasil.app) passes cleanly to Caddy stand-in.
	fbClient := &http.Client{
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{ServerName: fallbackSNI, RootCAs: fbPool},
			DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, network, pubLn.Addr().String())
			},
		},
	}
	fbResp, err := fbClient.Get("https://" + fallbackSNI + "/")
	if err != nil {
		t.Fatalf("fallback request failed: %v", err)
	}
	fbBody, _ := io.ReadAll(fbResp.Body)
	_ = fbResp.Body.Close()
	if string(fbBody) != "caddy-fallback-ok" {
		t.Fatalf("unexpected fallback body: %q", fbBody)
	}

	// 7. Unknown tunnel hostname closes without reaching fallback.
	badHost := "aaaaaaaaaaaaaaaa." + domain
	badConn, err := tls.Dial("tcp", pubLn.Addr().String(), &tls.Config{
		ServerName:         badHost,
		InsecureSkipVerify: true,
	})
	if err == nil {
		_ = badConn.Close()
		t.Fatal("expected unknown tunnel hostname to be closed")
	}
}
