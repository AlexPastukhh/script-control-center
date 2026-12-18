package main

import (
	"bytes"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type TLSInfo struct {
	CAPath          string
	CertPath        string
	KeyPath         string
	CADERSHA256     string
	CAPEMFileSHA256 string
	CAThumbprint    string
}

const (
	caCertFile     = "ca.crt"
	serverCertFile = "server.crt"
	serverKeyFile  = "server.key"
)

// InitTLSFiles creates a small local CA and a server certificate trusted through the normal
// standard x509 trust store (Windows CurrentUser Root for the pilot). Existing complete files are
// re-validated as a CA -> server chain, including validity, SAN, ServerAuth and key matching.
func InitTLSFiles(dir string) (TLSInfo, error) {
	if dir == "" || strings.ContainsAny(dir, "\x00\r\n") || !filepath.IsAbs(dir) {
		return TLSInfo{}, errors.New("TLS directory must be an absolute path")
	}
	dir = filepath.Clean(dir)
	caPath := filepath.Join(dir, caCertFile)
	certPath := filepath.Join(dir, serverCertFile)
	keyPath := filepath.Join(dir, serverKeyFile)

	allExist, anyExist := fileExistence(caPath, certPath, keyPath)
	if anyExist && !allExist {
		return TLSInfo{}, errors.New("TLS files are incomplete; refusing to mix old and new material")
	}
	if allExist {
		return ValidateTLSMaterial(caPath, certPath, keyPath)
	}

	if err := os.MkdirAll(dir, 0o700); err != nil {
		return TLSInfo{}, fmt.Errorf("create TLS directory: %w", err)
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		return TLSInfo{}, fmt.Errorf("protect TLS directory: %w", err)
	}

	now := time.Now().UTC()
	caKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		return TLSInfo{}, fmt.Errorf("generate CA key: %w", err)
	}
	serverKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		return TLSInfo{}, fmt.Errorf("generate server key: %w", err)
	}
	caSerial, err := randomSerial()
	if err != nil {
		return TLSInfo{}, err
	}
	leafSerial, err := randomSerial()
	if err != nil {
		return TLSInfo{}, err
	}

	caTemplate := &x509.Certificate{
		SerialNumber: caSerial,
		Subject: pkix.Name{
			CommonName:   "Fortis OpenCode Proxy Local CA",
			Organization: []string{"Fortis local pilot"},
		},
		NotBefore:             now.Add(-5 * time.Minute),
		NotAfter:              now.AddDate(2, 0, 0),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		MaxPathLen:            0,
		MaxPathLenZero:        true,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTemplate, caTemplate, &caKey.PublicKey, caKey)
	if err != nil {
		return TLSInfo{}, fmt.Errorf("create CA certificate: %w", err)
	}
	caCert, err := x509.ParseCertificate(caDER)
	if err != nil {
		return TLSInfo{}, fmt.Errorf("parse CA certificate: %w", err)
	}

	leafTemplate := &x509.Certificate{
		SerialNumber: leafSerial,
		Subject: pkix.Name{
			CommonName:   "Fortis OpenCode Proxy",
			Organization: []string{"Fortis local pilot"},
		},
		DNSNames:              []string{"localhost"},
		IPAddresses:           []net.IP{net.ParseIP("127.0.0.1"), net.ParseIP("::1")},
		NotBefore:             now.Add(-5 * time.Minute),
		NotAfter:              now.AddDate(1, 0, 0),
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafTemplate, caCert, &serverKey.PublicKey, caKey)
	if err != nil {
		return TLSInfo{}, fmt.Errorf("create server certificate: %w", err)
	}

	caPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER})
	leafPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafDER})
	certChainPEM := append(append([]byte{}, leafPEM...), caPEM...)
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(serverKey)})

	if err := writeFileExclusive(caPath, caPEM, 0o644); err != nil {
		return TLSInfo{}, fmt.Errorf("write CA certificate: %w", err)
	}
	if err := writeFileExclusive(certPath, certChainPEM, 0o644); err != nil {
		cleanupTLSFiles(caPath)
		return TLSInfo{}, fmt.Errorf("write server certificate: %w", err)
	}
	if err := writeFileExclusive(keyPath, keyPEM, 0o600); err != nil {
		cleanupTLSFiles(caPath, certPath)
		return TLSInfo{}, fmt.Errorf("write server key: %w", err)
	}

	info, err := ValidateTLSMaterial(caPath, certPath, keyPath)
	if err != nil {
		cleanupTLSFiles(caPath, certPath, keyPath)
		return TLSInfo{}, err
	}
	return info, nil
}

func cleanupTLSFiles(paths ...string) {
	for _, p := range paths {
		_ = os.Remove(p)
	}
}

func fileExistence(paths ...string) (all bool, any bool) {
	all = true
	for _, p := range paths {
		if _, err := os.Lstat(p); err == nil {
			any = true
		} else {
			all = false
		}
	}
	return all, any
}

func randomSerial() (*big.Int, error) {
	limit := new(big.Int).Lsh(big.NewInt(1), 128)
	n, err := rand.Int(rand.Reader, limit)
	if err != nil {
		return nil, fmt.Errorf("generate certificate serial: %w", err)
	}
	if n.Sign() <= 0 {
		n.SetInt64(1)
	}
	return n, nil
}

func writeFileExclusive(path string, data []byte, mode os.FileMode) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, mode)
	if err != nil {
		return err
	}
	writeErr := error(nil)
	if _, err := f.Write(data); err != nil {
		writeErr = err
	}
	closeErr := f.Close()
	if writeErr != nil {
		_ = os.Remove(path)
		return writeErr
	}
	if closeErr != nil {
		_ = os.Remove(path)
		return closeErr
	}
	return nil
}

func parsePEMCertificates(data []byte) ([]*x509.Certificate, error) {
	var certs []*x509.Certificate
	rest := data
	for {
		block, remainder := pem.Decode(rest)
		if block == nil {
			break
		}
		if block.Type != "CERTIFICATE" {
			return nil, fmt.Errorf("unexpected PEM block type %q", block.Type)
		}
		cert, err := x509.ParseCertificate(block.Bytes)
		if err != nil {
			return nil, fmt.Errorf("parse PEM certificate: %w", err)
		}
		certs = append(certs, cert)
		rest = remainder
	}
	if len(bytes.TrimSpace(rest)) != 0 {
		return nil, errors.New("trailing non-PEM data in certificate file")
	}
	if len(certs) == 0 {
		return nil, errors.New("no certificates in PEM file")
	}
	return certs, nil
}

// ValidateTLSMaterial verifies the complete CA -> server relationship, validity windows, SAN,
// ServerAuth extended key usage and private-key/public-certificate matching. It also keeps the
// certificate DER SHA-256 distinct from the PEM file SHA-256.
func ValidateTLSMaterial(caPath, certPath, keyPath string) (TLSInfo, error) {
	for name, path := range map[string]string{"tlsCAFile": caPath, "tlsCertFile": certPath, "tlsKeyFile": keyPath} {
		if err := validateRegularFile(name, path); err != nil {
			return TLSInfo{}, err
		}
	}
	caPEM, err := os.ReadFile(caPath)
	if err != nil {
		return TLSInfo{}, fmt.Errorf("read CA certificate: %w", err)
	}
	caCerts, err := parsePEMCertificates(caPEM)
	if err != nil {
		return TLSInfo{}, fmt.Errorf("parse CA certificate: %w", err)
	}
	if len(caCerts) != 1 {
		return TLSInfo{}, errors.New("CA file must contain exactly one certificate")
	}
	caCert := caCerts[0]
	now := time.Now().UTC()
	if now.Before(caCert.NotBefore) || now.After(caCert.NotAfter) {
		return TLSInfo{}, errors.New("CA certificate is not currently valid")
	}
	if !caCert.IsCA || !caCert.BasicConstraintsValid {
		return TLSInfo{}, errors.New("CA certificate is missing basic constraint CA=true")
	}
	if caCert.KeyUsage&x509.KeyUsageCertSign == 0 {
		return TLSInfo{}, errors.New("CA certificate is missing keyCertSign key usage")
	}

	certPEM, err := os.ReadFile(certPath)
	if err != nil {
		return TLSInfo{}, fmt.Errorf("read server certificate: %w", err)
	}
	serverCerts, err := parsePEMCertificates(certPEM)
	if err != nil {
		return TLSInfo{}, fmt.Errorf("parse server certificate: %w", err)
	}
	if len(serverCerts) < 1 || len(serverCerts) > 2 {
		return TLSInfo{}, errors.New("server certificate file must contain the leaf certificate and optional CA certificate")
	}
	leaf := serverCerts[0]
	if len(serverCerts) == 2 && !bytes.Equal(serverCerts[1].Raw, caCert.Raw) {
		return TLSInfo{}, errors.New("server certificate chain contains an unexpected CA certificate")
	}
	if now.Before(leaf.NotBefore) || now.After(leaf.NotAfter) {
		return TLSInfo{}, errors.New("server certificate is not currently valid")
	}
	serverAuth := false
	for _, usage := range leaf.ExtKeyUsage {
		if usage == x509.ExtKeyUsageServerAuth {
			serverAuth = true
			break
		}
	}
	if !serverAuth {
		return TLSInfo{}, errors.New("server certificate is missing extKeyUsage serverAuth")
	}
	for _, host := range []string{"127.0.0.1", "::1", "localhost"} {
		if err := leaf.VerifyHostname(host); err != nil {
			return TLSInfo{}, fmt.Errorf("server certificate SAN does not cover %s: %w", host, err)
		}
	}
	if err := leaf.CheckSignatureFrom(caCert); err != nil {
		return TLSInfo{}, fmt.Errorf("server certificate is not signed directly by the CA: %w", err)
	}
	roots := x509.NewCertPool()
	roots.AddCert(caCert)
	if _, err := leaf.Verify(x509.VerifyOptions{
		Roots:       roots,
		CurrentTime: now,
		DNSName:     "127.0.0.1",
		KeyUsages:   []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}); err != nil {
		return TLSInfo{}, fmt.Errorf("CA -> server certificate chain verification failed: %w", err)
	}

	keyPair, err := tls.LoadX509KeyPair(certPath, keyPath)
	if err != nil {
		return TLSInfo{}, fmt.Errorf("server certificate/private key mismatch: %w", err)
	}
	signer, ok := keyPair.PrivateKey.(crypto.Signer)
	if !ok {
		return TLSInfo{}, errors.New("server private key does not implement crypto.Signer")
	}
	certPub, err := x509.MarshalPKIXPublicKey(leaf.PublicKey)
	if err != nil {
		return TLSInfo{}, fmt.Errorf("marshal server certificate public key: %w", err)
	}
	keyPub, err := x509.MarshalPKIXPublicKey(signer.Public())
	if err != nil {
		return TLSInfo{}, fmt.Errorf("marshal server private key public key: %w", err)
	}
	if !bytes.Equal(certPub, keyPub) || len(keyPair.Certificate) == 0 || !bytes.Equal(keyPair.Certificate[0], leaf.Raw) {
		return TLSInfo{}, errors.New("server private key does not match the leaf certificate")
	}

	derHash := sha256.Sum256(caCert.Raw)
	pemHash := sha256.Sum256(caPEM)
	thumb := sha1.Sum(caCert.Raw)
	return TLSInfo{
		CAPath:          caPath,
		CertPath:        certPath,
		KeyPath:         keyPath,
		CADERSHA256:     hex.EncodeToString(derHash[:]),
		CAPEMFileSHA256: hex.EncodeToString(pemHash[:]),
		CAThumbprint:    strings.ToUpper(hex.EncodeToString(thumb[:])),
	}, nil
}

func LoadServerTLSConfig(caPath, certPath, keyPath string) (*tls.Config, error) {
	if _, err := ValidateTLSMaterial(caPath, certPath, keyPath); err != nil {
		return nil, err
	}
	cert, err := tls.LoadX509KeyPair(certPath, keyPath)
	if err != nil {
		return nil, fmt.Errorf("load TLS key pair: %w", err)
	}
	return &tls.Config{
		MinVersion:   tls.VersionTLS12,
		NextProtos:   []string{"http/1.1"},
		Certificates: []tls.Certificate{cert},
	}, nil
}
