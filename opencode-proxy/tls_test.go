package main

import (
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/pem"
	"io"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestInitTLSFilesAndStandardTrustVerification(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "tls")
	info, err := InitTLSFiles(dir)
	if err != nil {
		t.Fatalf("InitTLSFiles: %v", err)
	}
	if len(info.CADERSHA256) != 64 || len(info.CAPEMFileSHA256) != 64 || len(info.CAThumbprint) != 40 {
		t.Fatalf("invalid fingerprints: %+v", info)
	}
	if info.CADERSHA256 == info.CAPEMFileSHA256 {
		t.Fatal("DER and PEM file SHA-256 unexpectedly equal")
	}
	caPEM, err := os.ReadFile(info.CAPath)
	if err != nil {
		t.Fatal(err)
	}
	pemHash := sha256.Sum256(caPEM)
	if hex.EncodeToString(pemHash[:]) != info.CAPEMFileSHA256 {
		t.Fatal("PEM file SHA-256 mismatch")
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(caPEM) {
		t.Fatal("CA not parseable")
	}
	caBlock, _ := pem.Decode(caPEM)
	caCert, err := x509.ParseCertificate(caBlock.Bytes)
	if err != nil {
		t.Fatal(err)
	}
	derHash := sha256.Sum256(caCert.Raw)
	if hex.EncodeToString(derHash[:]) != info.CADERSHA256 {
		t.Fatal("DER SHA-256 mismatch")
	}

	cfg, err := LoadServerTLSConfig(info.CAPath, info.CertPath, info.KeyPath)
	if err != nil {
		t.Fatal(err)
	}
	ln, err := tls.Listen("tcp4", "127.0.0.1:0", cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				_, _ = io.WriteString(c, "ok")
			}(conn)
		}
	}()

	good := &tls.Config{RootCAs: pool, ServerName: "127.0.0.1", MinVersion: tls.VersionTLS12, NextProtos: []string{"http/1.1"}}
	conn, err := tls.DialWithDialer(&net.Dialer{Timeout: 2 * time.Second}, "tcp4", ln.Addr().String(), good)
	if err != nil {
		t.Fatalf("standard trust verification failed: %v", err)
	}
	if conn.ConnectionState().NegotiatedProtocol != "http/1.1" {
		t.Fatalf("unexpected ALPN: %q", conn.ConnectionState().NegotiatedProtocol)
	}
	buf := make([]byte, 2)
	if _, err := io.ReadFull(conn, buf); err != nil || string(buf) != "ok" {
		t.Fatalf("TLS read: %q %v", string(buf), err)
	}
	_ = conn.Close()

	untrusted := &tls.Config{ServerName: "127.0.0.1", MinVersion: tls.VersionTLS12}
	if _, err := tls.DialWithDialer(&net.Dialer{Timeout: 2 * time.Second}, "tcp4", ln.Addr().String(), untrusted); err == nil {
		t.Fatal("untrusted CA was accepted")
	}
	wrongName := &tls.Config{RootCAs: pool, ServerName: "wrong.invalid", MinVersion: tls.VersionTLS12}
	if _, err := tls.DialWithDialer(&net.Dialer{Timeout: 2 * time.Second}, "tcp4", ln.Addr().String(), wrongName); err == nil {
		t.Fatal("wrong hostname was accepted")
	}

	again, err := InitTLSFiles(dir)
	if err != nil {
		t.Fatal(err)
	}
	if again.CADERSHA256 != info.CADERSHA256 || again.CAPEMFileSHA256 != info.CAPEMFileSHA256 {
		t.Fatal("CA changed on repeated init")
	}

	// Existing complete material is validated; a tampered key is rejected.
	badDir := t.TempDir()
	badInfo, err := InitTLSFiles(badDir)
	if err != nil {
		t.Fatal(err)
	}
	wrongKey := newTestRSAKey(t)
	writePEMFile(t, badInfo.KeyPath, "RSA PRIVATE KEY", x509.MarshalPKCS1PrivateKey(wrongKey))
	if _, err := InitTLSFiles(badDir); err == nil {
		t.Fatal("tampered existing private key was accepted")
	}

	partialDir := filepath.Join(t.TempDir(), "partial")
	if err := os.MkdirAll(partialDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(partialDir, caCertFile), caPEM, 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := InitTLSFiles(partialDir); err == nil || !strings.Contains(err.Error(), "incomplete") {
		t.Fatalf("partial TLS files not rejected: %v", err)
	}
}

func TestValidateTLSMaterialRejectsInvalidChainsAndProperties(t *testing.T) {
	tests := []struct {
		name        string
		caMutate    func(*x509.Certificate)
		leafMutate  func(*x509.Certificate)
		wrongKey    bool
		otherSigner bool
		want        string
	}{
		{
			name: "expired server certificate",
			leafMutate: func(c *x509.Certificate) {
				c.NotBefore = time.Now().Add(-2 * time.Hour)
				c.NotAfter = time.Now().Add(-time.Hour)
			},
			want: "server certificate is not currently valid",
		},
		{
			name: "expired CA certificate",
			caMutate: func(c *x509.Certificate) {
				c.NotBefore = time.Now().Add(-2 * time.Hour)
				c.NotAfter = time.Now().Add(-time.Hour)
			},
			want: "CA certificate is not currently valid",
		},
		{
			name: "missing 127.0.0.1 SAN",
			leafMutate: func(c *x509.Certificate) {
				c.DNSNames = []string{"localhost"}
				c.IPAddresses = []net.IP{net.ParseIP("::1")}
			},
			want: "SAN does not cover 127.0.0.1",
		},
		{
			name: "missing localhost SAN",
			leafMutate: func(c *x509.Certificate) {
				c.DNSNames = nil
				c.IPAddresses = []net.IP{net.ParseIP("127.0.0.1"), net.ParseIP("::1")}
			},
			want: "SAN does not cover localhost",
		},
		{
			name: "missing serverAuth EKU",
			leafMutate: func(c *x509.Certificate) {
				c.ExtKeyUsage = []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth}
			},
			want: "serverAuth",
		},
		{
			name:        "server certificate signed by other CA",
			otherSigner: true,
			want:        "not signed directly by the CA",
		},
		{
			name:     "private key mismatch",
			wrongKey: true,
			want:     "private key",
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			files := writeCustomTLS(t, dir, tc.caMutate, tc.leafMutate, tc.wrongKey, tc.otherSigner)
			_, err := ValidateTLSMaterial(files.ca, files.cert, files.key)
			if err == nil {
				t.Fatal("invalid TLS material accepted")
			}
			if !strings.Contains(strings.ToLower(err.Error()), strings.ToLower(tc.want)) {
				t.Fatalf("error %q does not contain %q", err.Error(), tc.want)
			}
		})
	}

	dir := t.TempDir()
	files := writeCustomTLS(t, dir, nil, nil, false, false)
	info, err := ValidateTLSMaterial(files.ca, files.cert, files.key)
	if err != nil {
		t.Fatalf("valid custom material rejected: %v", err)
	}
	if info.CADERSHA256 == info.CAPEMFileSHA256 {
		t.Fatal("hashes not distinguished")
	}
}

type testTLSFiles struct {
	ca, cert, key string
}

func writeCustomTLS(t *testing.T, dir string, caMutate, leafMutate func(*x509.Certificate), wrongKey, otherSigner bool) testTLSFiles {
	t.Helper()
	now := time.Now().UTC()
	caKey := newTestRSAKey(t)
	caTemplate := &x509.Certificate{
		SerialNumber:          big.NewInt(1001),
		Subject:               pkix.Name{CommonName: "Test Local CA"},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.AddDate(1, 0, 0),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
	}
	if caMutate != nil {
		caMutate(caTemplate)
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTemplate, caTemplate, &caKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	caPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER})

	leafKey := newTestRSAKey(t)
	signKey := caKey
	parsedCA, err := x509.ParseCertificate(caDER)
	if err != nil {
		t.Fatal(err)
	}
	caCertForSign := parsedCA
	if otherSigner {
		otherKey := newTestRSAKey(t)
		otherTemplate := &x509.Certificate{
			SerialNumber:          big.NewInt(2002),
			Subject:               pkix.Name{CommonName: "Other CA"},
			NotBefore:             now.Add(-time.Hour),
			NotAfter:              now.AddDate(1, 0, 0),
			IsCA:                  true,
			BasicConstraintsValid: true,
			KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		}
		otherDER, err := x509.CreateCertificate(rand.Reader, otherTemplate, otherTemplate, &otherKey.PublicKey, otherKey)
		if err != nil {
			t.Fatal(err)
		}
		otherCert, err := x509.ParseCertificate(otherDER)
		if err != nil {
			t.Fatal(err)
		}
		signKey = otherKey
		caCertForSign = otherCert
	}
	leafTemplate := &x509.Certificate{
		SerialNumber:          big.NewInt(3003),
		Subject:               pkix.Name{CommonName: "Test Server"},
		DNSNames:              []string{"localhost"},
		IPAddresses:           []net.IP{net.ParseIP("127.0.0.1"), net.ParseIP("::1")},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.AddDate(1, 0, 0),
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
	}
	if leafMutate != nil {
		leafMutate(leafTemplate)
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafTemplate, caCertForSign, &leafKey.PublicKey, signKey)
	if err != nil {
		t.Fatal(err)
	}
	leafPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafDER})

	keyToWrite := leafKey
	if wrongKey {
		keyToWrite = newTestRSAKey(t)
	}
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(keyToWrite)})

	files := testTLSFiles{
		ca:   filepath.Join(dir, caCertFile),
		cert: filepath.Join(dir, serverCertFile),
		key:  filepath.Join(dir, serverKeyFile),
	}
	if err := os.WriteFile(files.ca, caPEM, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(files.cert, leafPEM, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(files.key, keyPEM, 0o600); err != nil {
		t.Fatal(err)
	}
	return files
}

func newTestRSAKey(t *testing.T) *rsa.PrivateKey {
	t.Helper()
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	return key
}

func writePEMFile(t *testing.T, path, blockType string, der []byte) {
	t.Helper()
	data := pem.EncodeToMemory(&pem.Block{Type: blockType, Bytes: der})
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
}
