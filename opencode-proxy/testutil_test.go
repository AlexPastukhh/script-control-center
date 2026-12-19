package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha1"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"
)

const (
	testContainerID  = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	testInstanceID   = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	testAuthUser     = "opencode"
	testAuthPass     = "independent-windows-proxy-password-0123456789"
	testOpenCodePass = "existing-opencode-password-0123456789"
)

type mockDockerControl struct {
	Log          string `json:"log"`
	UpstreamPort int    `json:"upstreamPort"`
	NodePath     string `json:"nodePath"`
	Mode         string `json:"mode"`
}

type mockSpawn struct {
	Event string            `json:"event"`
	PID   int               `json:"pid"`
	Args  []string          `json:"args"`
	Env   map[string]string `json:"env"`
	Time  float64           `json:"time"`
}

type mockDocker struct {
	dir     string
	exe     string
	control string
	log     string
	node    string
}

func setupMockDocker(t *testing.T) *mockDocker {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("local mock docker uses POSIX execv; Windows runtime is intentionally untested")
	}
	nodePath, err := exec.LookPath("node")
	if err != nil {
		t.Skip("node executable not available for mock relay")
	}
	if _, err := exec.LookPath("python3"); err != nil {
		t.Skip("python3 executable not available for mock docker")
	}
	src, err := os.ReadFile(filepath.Join("testdata", "mockdocker.py"))
	if err != nil {
		t.Fatalf("read mock docker source: %v", err)
	}
	dir := t.TempDir()
	exe := filepath.Join(dir, "mockdocker.py")
	if err := os.WriteFile(exe, src, 0o755); err != nil {
		t.Fatalf("write mock docker: %v", err)
	}
	m := &mockDocker{
		dir:     dir,
		exe:     exe,
		control: filepath.Join(dir, "control.json"),
		log:     filepath.Join(dir, "spawns.log"),
		node:    nodePath,
	}
	m.setMode(t, "normal", 0)
	return m
}

func (m *mockDocker) setControl(t *testing.T, ctl mockDockerControl) {
	t.Helper()
	ctl.Log = m.log
	ctl.NodePath = m.node
	if ctl.Mode == "" {
		ctl.Mode = "normal"
	}
	data, err := json.Marshal(ctl)
	if err != nil {
		t.Fatal(err)
	}
	tmp := m.control + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(tmp, m.control); err != nil {
		t.Fatal(err)
	}
}

func (m *mockDocker) setMode(t *testing.T, mode string, upstreamPort int) {
	t.Helper()
	m.setControl(t, mockDockerControl{Mode: mode, UpstreamPort: upstreamPort})
}

func (m *mockDocker) spawns(t *testing.T) []mockSpawn {
	t.Helper()
	data, err := os.ReadFile(m.log)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		t.Fatal(err)
	}
	var out []mockSpawn
	for _, line := range bytes.Split(bytes.TrimSpace(data), []byte("\n")) {
		if len(line) == 0 {
			continue
		}
		var s mockSpawn
		if err := json.Unmarshal(line, &s); err != nil {
			t.Fatalf("parse mock spawn log %q: %v", string(line), err)
		}
		out = append(out, s)
	}
	return out
}

func processExists(pid int) bool {
	if runtime.GOOS != "linux" {
		return false
	}
	_, err := os.Stat(fmt.Sprintf("/proc/%d", pid))
	return err == nil
}

type testUpstream struct {
	server      *http.Server
	listener    net.Listener
	port        int
	mu          sync.Mutex
	requests    []recordedRequest
	slowCh      chan struct{}
	slowMu      sync.Mutex
	slowDone    chan struct{}
	slowStarted chan struct{}
}

type recordedRequest struct {
	Method string
	Path   string
	Header http.Header
	Body   []byte
}

func newTestUpstream(t *testing.T) *testUpstream {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	u := &testUpstream{
		listener:    ln,
		port:        ln.Addr().(*net.TCPAddr).Port,
		slowCh:      make(chan struct{}),
		slowDone:    make(chan struct{}, 8),
		slowStarted: make(chan struct{}, 8),
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/", u.handleRoot)
	mux.HandleFunc("/api/info", u.handleInfo)
	mux.HandleFunc("/api/config", u.handleConfig)
	mux.HandleFunc("/api/event", u.handleEvent)
	mux.HandleFunc("/slow", u.handleSlow)
	mux.HandleFunc("/hold", u.handleHold)
	mux.HandleFunc("/ws", u.handleWS)
	u.server = &http.Server{Handler: mux, ErrorLog: log.New(io.Discard, "", 0)}
	go func() { _ = u.server.Serve(ln) }()
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = u.server.Shutdown(ctx)
		_ = u.server.Close()
	})
	return u
}

func (u *testUpstream) record(r *http.Request, body []byte) {
	u.mu.Lock()
	defer u.mu.Unlock()
	u.requests = append(u.requests, recordedRequest{
		Method: r.Method,
		Path:   r.URL.Path,
		Header: r.Header.Clone(),
		Body:   append([]byte(nil), body...),
	})
}

func (u *testUpstream) recorded() []recordedRequest {
	u.mu.Lock()
	defer u.mu.Unlock()
	out := make([]recordedRequest, len(u.requests))
	copy(out, u.requests)
	return out
}

func (u *testUpstream) expectedAuthHeader() string {
	return "Basic " + base64.StdEncoding.EncodeToString([]byte(openCodeUsername+":"+testOpenCodePass))
}

func (u *testUpstream) requireAuth(w http.ResponseWriter, r *http.Request) bool {
	if r.Header.Get("Authorization") != u.expectedAuthHeader() {
		w.Header().Set("WWW-Authenticate", `Basic realm="Secure Area"`)
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = io.WriteString(w, "unauthorized\n")
		return false
	}
	return true
}

func (u *testUpstream) handleRoot(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	u.record(r, body)
	if r.URL.Path == "/" {
		_, _ = io.WriteString(w, "open code root")
		return
	}
	http.NotFound(w, r)
}

func (u *testUpstream) handleInfo(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	u.record(r, body)
	if !u.requireAuth(w, r) {
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_, _ = io.WriteString(w, `{"version":"2.5.1","pid":1,"url":"http://127.0.0.1:4096"}`)
}

func (u *testUpstream) handleConfig(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	u.record(r, body)
	if !u.requireAuth(w, r) {
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_, _ = io.WriteString(w, `{"ok":true}`)
}

func (u *testUpstream) handleEvent(w http.ResponseWriter, r *http.Request) {
	u.record(r, nil)
	if !u.requireAuth(w, r) {
		return
	}
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "no flusher", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(http.StatusOK)
	_, _ = io.WriteString(w, "data: event-one\n\n")
	flusher.Flush()
	select {
	case <-r.Context().Done():
		u.slowDone <- struct{}{}
		return
	case <-time.After(150 * time.Millisecond):
	}
	_, _ = io.WriteString(w, "data: event-two\n\n")
	flusher.Flush()
	<-r.Context().Done()
	u.slowDone <- struct{}{}
}

func (u *testUpstream) handleSlow(w http.ResponseWriter, r *http.Request) {
	u.record(r, nil)
	if !u.requireAuth(w, r) {
		return
	}
	u.slowStarted <- struct{}{}
	select {
	case <-r.Context().Done():
		u.slowDone <- struct{}{}
		return
	case <-u.slowCh:
		_, _ = io.WriteString(w, "slow-ok")
	}
}

func (u *testUpstream) handleHold(w http.ResponseWriter, r *http.Request) {
	u.record(r, nil)
	if !u.requireAuth(w, r) {
		return
	}
	<-r.Context().Done()
	u.slowDone <- struct{}{}
}

func (u *testUpstream) handleWS(w http.ResponseWriter, r *http.Request) {
	u.record(r, nil)
	if !u.requireAuth(w, r) {
		return
	}
	if !strings.EqualFold(r.Header.Get("Upgrade"), "websocket") {
		http.Error(w, "not websocket", http.StatusBadRequest)
		return
	}
	key := r.Header.Get("Sec-WebSocket-Key")
	if key == "" {
		http.Error(w, "missing key", http.StatusBadRequest)
		return
	}
	hijacker, ok := w.(http.Hijacker)
	if !ok {
		http.Error(w, "no hijacker", http.StatusInternalServerError)
		return
	}
	conn, rw, err := hijacker.Hijack()
	if err != nil {
		return
	}
	defer conn.Close()
	magic := "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
	sum := sha1.Sum([]byte(key + magic))
	accept := base64.StdEncoding.EncodeToString(sum[:])
	_, _ = io.WriteString(rw, "HTTP/1.1 101 Switching Protocols\r\n")
	_, _ = io.WriteString(rw, "Upgrade: websocket\r\n")
	_, _ = io.WriteString(rw, "Connection: Upgrade\r\n")
	_, _ = io.WriteString(rw, "Sec-WebSocket-Accept: "+accept+"\r\n\r\n")
	if err := rw.Flush(); err != nil {
		return
	}
	for {
		payload, opcode, err := readWSFrame(rw.Reader)
		if err != nil {
			return
		}
		if opcode == 8 {
			_ = writeWSFrame(rw.Writer, 8, payload)
			_ = rw.Flush()
			return
		}
		if err := writeWSFrame(rw.Writer, opcode, payload); err != nil {
			return
		}
		if err := rw.Flush(); err != nil {
			return
		}
	}
}

func readWSFrame(r *bufio.Reader) ([]byte, byte, error) {
	h1, err := r.ReadByte()
	if err != nil {
		return nil, 0, err
	}
	h2, err := r.ReadByte()
	if err != nil {
		return nil, 0, err
	}
	opcode := h1 & 0x0f
	masked := h2&0x80 != 0
	length := int(h2 & 0x7f)
	switch length {
	case 126:
		var b [2]byte
		if _, err := io.ReadFull(r, b[:]); err != nil {
			return nil, 0, err
		}
		length = int(b[0])<<8 | int(b[1])
	case 127:
		var b [8]byte
		if _, err := io.ReadFull(r, b[:]); err != nil {
			return nil, 0, err
		}
		length = 0
		for _, x := range b {
			length = length<<8 | int(x)
		}
	}
	if length < 0 || length > 1<<20 {
		return nil, 0, fmt.Errorf("invalid frame length %d", length)
	}
	var mask [4]byte
	if masked {
		if _, err := io.ReadFull(r, mask[:]); err != nil {
			return nil, 0, err
		}
	}
	payload := make([]byte, length)
	if _, err := io.ReadFull(r, payload); err != nil {
		return nil, 0, err
	}
	if masked {
		for i := range payload {
			payload[i] ^= mask[i%4]
		}
	}
	return payload, opcode, nil
}

func writeWSFrame(w *bufio.Writer, opcode byte, payload []byte) error {
	if err := w.WriteByte(0x80 | opcode); err != nil {
		return err
	}
	n := len(payload)
	switch {
	case n < 126:
		if err := w.WriteByte(byte(n)); err != nil {
			return err
		}
	case n <= 0xffff:
		if err := w.WriteByte(126); err != nil {
			return err
		}
		if err := w.WriteByte(byte(n >> 8)); err != nil {
			return err
		}
		if err := w.WriteByte(byte(n)); err != nil {
			return err
		}
	default:
		return fmt.Errorf("test frame too large: %d", n)
	}
	_, err := w.Write(payload)
	return err
}

func writeMaskedWSClientFrame(w io.Writer, opcode byte, payload []byte) error {
	mask := [4]byte{0x12, 0x34, 0x56, 0x78}
	masked := make([]byte, len(payload))
	for i, b := range payload {
		masked[i] = b ^ mask[i%4]
	}
	if _, err := w.Write([]byte{0x80 | opcode, 0x80 | byte(len(payload))}); err != nil {
		return err
	}
	if _, err := w.Write(mask[:]); err != nil {
		return err
	}
	_, err := w.Write(masked)
	return err
}

type proxyTestEnv struct {
	proxy      *Proxy
	upstream   *testUpstream
	mockDocker *mockDocker
	cfg        Config
	logs       *bytes.Buffer
	caPath     string
	serverURL  string
}

func newTestProxyEnv(t *testing.T, mutate func(*Config), timeouts Timeouts) *proxyTestEnv {
	t.Helper()
	upstream := newTestUpstream(t)
	mock := setupMockDocker(t)
	mock.setMode(t, "normal", upstream.port)
	tlsDir := filepath.Join(t.TempDir(), "tls")
	info, err := InitTLSFiles(tlsDir)
	if err != nil {
		t.Fatalf("init TLS: %v", err)
	}
	cfg := Config{
		ListenAddr:           "127.0.0.1:0",
		DockerPath:           mock.exe,
		DockerContext:        "desktop-linux",
		DockerEndpoint:       expectedDockerEndpoint,
		ContainerID:          testContainerID,
		LinuxUser:            "1000:1000",
		LinuxNodePath:        "/usr/local/bin/node",
		AuthUsername:         testAuthUser,
		AuthPassword:         testAuthPass,
		OpenCodePassword:     testOpenCodePass,
		TLSCAFile:            info.CAPath,
		TLSCertFile:          info.CertPath,
		TLSKeyFile:           info.KeyPath,
		InstanceID:           testInstanceID,
		StopRequestFile:      filepath.Join(t.TempDir(), "proxy-"+testInstanceID+".stop"),
		MaxClientConnections: 8,
		MaxChildProcesses:    8,
	}
	if mutate != nil {
		mutate(&cfg)
	}
	logs := &bytes.Buffer{}
	logger := log.New(logs, "test-proxy: ", 0)
	p, err := NewProxy(cfg, timeouts, logger)
	if err != nil {
		t.Fatalf("NewProxy: %v", err)
	}
	if err := p.Start(); err != nil {
		t.Fatalf("Start: %v", err)
	}
	env := &proxyTestEnv{
		proxy:      p,
		upstream:   upstream,
		mockDocker: mock,
		cfg:        cfg,
		logs:       logs,
		caPath:     info.CAPath,
		serverURL:  "https://" + p.ListenAddr(),
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = p.Shutdown(ctx)
		if env.logs.Len() > 0 {
			t.Logf("proxy logs:\n%s", env.logs.String())
		}
	})
	return env
}

func (e *proxyTestEnv) tlsConfig(t *testing.T, serverName string) *tls.Config {
	t.Helper()
	pemBytes, err := os.ReadFile(e.caPath)
	if err != nil {
		t.Fatal(err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(pemBytes) {
		t.Fatal("failed to add test CA")
	}
	if serverName == "" {
		serverName = "127.0.0.1"
	}
	return &tls.Config{RootCAs: pool, ServerName: serverName, MinVersion: tls.VersionTLS12}
}

func (e *proxyTestEnv) client(t *testing.T) *http.Client {
	t.Helper()
	tr := &http.Transport{TLSClientConfig: e.tlsConfig(t, "127.0.0.1")}
	t.Cleanup(tr.CloseIdleConnections)
	return &http.Client{Transport: tr}
}

func (e *proxyTestEnv) newRequest(t *testing.T, method, path string, body io.Reader) *http.Request {
	t.Helper()
	req, err := http.NewRequest(method, e.serverURL+path, body)
	if err != nil {
		t.Fatal(err)
	}
	req.SetBasicAuth(testAuthUser, testAuthPass)
	return req
}

func (e *proxyTestEnv) waitChildrenZero(t *testing.T, within time.Duration) {
	t.Helper()
	deadline := time.Now().Add(within)
	for time.Now().Before(deadline) {
		if e.proxy.children.activeCount() == 0 {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("active child processes did not reach zero; active=%d", e.proxy.children.activeCount())
}

func (e *proxyTestEnv) assertNoSpawnPIDsAlive(t *testing.T) {
	t.Helper()
	for _, s := range e.mockDocker.spawns(t) {
		if processExists(s.PID) {
			t.Fatalf("mock docker child pid %d is still alive", s.PID)
		}
	}
}

func (e *proxyTestEnv) assertNoSecretInSpawns(t *testing.T) {
	t.Helper()
	for _, s := range e.mockDocker.spawns(t) {
		allArgs := strings.Join(s.Args, "\n")
		for _, secret := range []string{testAuthPass, testOpenCodePass} {
			if strings.Contains(allArgs, secret) {
				t.Fatalf("secret leaked into mock docker argv")
			}
		}
		for k, v := range s.Env {
			for _, secret := range []string{testAuthPass, testOpenCodePass} {
				if strings.Contains(v, secret) {
					t.Fatalf("secret leaked into mock docker env %s", k)
				}
			}
		}
	}
	if strings.Contains(e.logs.String(), testAuthPass) || strings.Contains(e.logs.String(), testOpenCodePass) {
		t.Fatalf("secret leaked into proxy logs")
	}
}

func closeBody(resp *http.Response) {
	if resp != nil && resp.Body != nil {
		_ = resp.Body.Close()
	}
}
