package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"encoding/base64"
	"io"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"
)

func TestProxyAuthRejectsBeforeSpawnAndUpstream(t *testing.T) {
	t.Setenv("FORTIS_TEST_SECRET_SENTINEL", testAuthPass)
	env := newTestProxyEnv(t, nil, DefaultTimeouts())
	client := env.client(t)
	client.Timeout = 2 * time.Second

	paths := []string{"/", "/api/info", "/api/config", "/api/event", "/slow", "/ws"}
	for _, path := range paths {
		t.Run("no-auth"+path, func(t *testing.T) {
			req, err := http.NewRequest(http.MethodGet, env.serverURL+path, nil)
			if err != nil {
				t.Fatal(err)
			}
			resp, err := client.Do(req)
			if err != nil {
				t.Fatalf("unauth request: %v", err)
			}
			closeBody(resp)
			if resp.StatusCode != http.StatusUnauthorized {
				t.Fatalf("status = %d, want 401", resp.StatusCode)
			}
			if !strings.Contains(resp.Header.Get("WWW-Authenticate"), "Basic") {
				t.Fatalf("missing Basic challenge: %q", resp.Header.Get("WWW-Authenticate"))
			}
		})
		t.Run("wrong-password"+path, func(t *testing.T) {
			req, err := http.NewRequest(http.MethodGet, env.serverURL+path, nil)
			if err != nil {
				t.Fatal(err)
			}
			req.SetBasicAuth(testAuthUser, "wrong-windows-password-0123456789")
			resp, err := client.Do(req)
			if err != nil {
				t.Fatalf("wrong-password request: %v", err)
			}
			closeBody(resp)
			if resp.StatusCode != http.StatusUnauthorized {
				t.Fatalf("status = %d, want 401", resp.StatusCode)
			}
		})
	}
	if len(env.mockDocker.spawns(t)) != 0 {
		t.Fatalf("docker child spawned before valid auth: %d", len(env.mockDocker.spawns(t)))
	}
	if len(env.upstream.recorded()) != 0 {
		t.Fatalf("upstream received requests before valid auth: %d", len(env.upstream.recorded()))
	}
	if env.proxy.children.activeCount() != 0 {
		t.Fatal("active child count nonzero after rejected auth")
	}
	env.assertNoSecretInSpawns(t)

	// A valid request finally spawns exactly the fixed docker exec and preserves OpenCode auth.
	req := env.newRequest(t, http.MethodGet, "/api/info", nil)
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("valid request: %v", err)
	}
	body, err := io.ReadAll(resp.Body)
	closeBody(resp)
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != http.StatusOK || !strings.Contains(string(body), `"version"`) {
		t.Fatalf("valid response %d %q", resp.StatusCode, string(body))
	}
	spawns := env.mockDocker.spawns(t)
	if len(spawns) != 1 {
		t.Fatalf("expected one spawn, got %d", len(spawns))
	}
	expectedArgs := []string{"--host", expectedDockerEndpoint, "exec", "-i", "--user", "1000:1000", testContainerID, "/usr/local/bin/node", "-e", fixedNodeEvalArg}
	if strings.Join(spawns[0].Args, "\x00") != strings.Join(expectedArgs, "\x00") {
		t.Fatalf("docker args mismatch: %v", spawns[0].Args)
	}
	reqs := env.upstream.recorded()
	if len(reqs) != 1 {
		t.Fatalf("upstream request count = %d", len(reqs))
	}
	auth := reqs[0].Header.Get("Authorization")
	if auth != env.upstream.expectedAuthHeader() {
		t.Fatalf("upstream Authorization mismatch: %q", auth)
	}
	if strings.Contains(auth, testAuthPass) || strings.Contains(strings.Join(reqs[0].Header["Authorization"], "\n"), testAuthPass) {
		t.Fatal("Windows credential forwarded upstream")
	}
	env.assertNoSecretInSpawns(t)
}

func TestProxyOpenCodeAuthIsPreserved(t *testing.T) {
	env := newTestProxyEnv(t, func(c *Config) {
		c.OpenCodePassword = "deliberately-wrong-opencode-password-0123456789"
	}, DefaultTimeouts())
	client := env.client(t)
	client.Timeout = 3 * time.Second
	req := env.newRequest(t, http.MethodGet, "/api/config", nil)
	resp, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	closeBody(resp)
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("upstream 401 was not preserved, got %d", resp.StatusCode)
	}
	reqs := env.upstream.recorded()
	if len(reqs) != 1 {
		t.Fatalf("upstream count = %d", len(reqs))
	}
	auth := reqs[0].Header.Get("Authorization")
	if auth == env.upstream.expectedAuthHeader() {
		t.Fatal("unexpected correct OpenCode auth")
	}
	if strings.Contains(auth, testAuthPass) {
		t.Fatal("Windows credential leaked to upstream on OpenCode auth failure")
	}
	env.assertNoSecretInSpawns(t)
}

func TestProxyTLSStandardTrustVerification(t *testing.T) {
	env := newTestProxyEnv(t, nil, DefaultTimeouts())
	addr := env.proxy.ListenAddr()

	conn, err := tlsDialForTest(addr, env.tlsConfig(t, "127.0.0.1"))
	if err != nil {
		t.Fatalf("trusted TLS dial failed: %v", err)
	}
	_ = conn.Close()

	if _, err := tlsDialForTest(addr, env.tlsConfig(t, "localhost")); err != nil {
		t.Fatalf("localhost SAN TLS dial failed: %v", err)
	}
	if _, err := tlsDialForTest(addr, &tlsConfigNoRoots); err == nil {
		t.Fatal("untrusted certificate accepted")
	}
	if _, err := tlsDialForTest(addr, env.tlsConfig(t, "wrong.invalid")); err == nil {
		t.Fatal("wrong hostname accepted")
	}
}

func TestProxySSEStreamingAndCancellation(t *testing.T) {
	env := newTestProxyEnv(t, nil, Timeouts{
		ResponseHeaderTimeout: 2 * time.Second,
		IdleConnTimeout:       200 * time.Millisecond,
		ChildCloseGrace:       100 * time.Millisecond,
		ChildKillWait:         1 * time.Second,
	})
	client := env.client(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	req := env.newRequest(t, http.MethodGet, "/api/event", nil).WithContext(ctx)
	resp, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer closeBody(resp)
	if resp.StatusCode != http.StatusOK || !strings.HasPrefix(resp.Header.Get("Content-Type"), "text/event-stream") {
		t.Fatalf("SSE response %d %q", resp.StatusCode, resp.Header.Get("Content-Type"))
	}
	br := bufio.NewReader(resp.Body)
	lineCh := make(chan string, 1)
	errCh := make(chan error, 1)
	go func() {
		line, err := br.ReadString('\n')
		if err != nil {
			errCh <- err
			return
		}
		lineCh <- line
	}()
	select {
	case line := <-lineCh:
		if !strings.Contains(line, "event-one") {
			t.Fatalf("unexpected first SSE line %q", line)
		}
	case err := <-errCh:
		t.Fatalf("read first SSE event: %v", err)
	case <-time.After(time.Second):
		t.Fatal("first SSE event was not flushed promptly")
	}
	// Drain the remainder of the first event block and wait for the second event.
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			t.Fatalf("read SSE stream: %v", err)
		}
		if strings.Contains(line, "event-two") {
			break
		}
	}
	cancel()
	_ = resp.Body.Close()
	env.waitChildrenZero(t, 2*time.Second)
	select {
	case <-env.upstream.slowDone:
	case <-time.After(200 * time.Millisecond):
	}
	if len(env.upstream.recorded()) != 1 || env.upstream.recorded()[0].Path != "/api/event" {
		t.Fatalf("unexpected upstream record: %+v", env.upstream.recorded())
	}
	if auth := env.upstream.recorded()[0].Header.Get("Authorization"); auth != env.upstream.expectedAuthHeader() {
		t.Fatalf("SSE upstream auth mismatch: %q", auth)
	}
	env.assertNoSpawnPIDsAlive(t)
	env.assertNoSecretInSpawns(t)
}

func TestProxyWebSocketUpgradeAuthAndEcho(t *testing.T) {
	env := newTestProxyEnv(t, nil, DefaultTimeouts())
	// Unauthenticated upgrade must fail without spawn.
	rawConn, err := tlsDialForTest(env.proxy.ListenAddr(), env.tlsConfig(t, "127.0.0.1"))
	if err != nil {
		t.Fatal(err)
	}
	_, _ = io.WriteString(rawConn, websocketRequest(env.proxy.ListenAddr(), "", true))
	br := bufio.NewReader(rawConn)
	statusLine, err := br.ReadString('\n')
	if err != nil || !strings.Contains(statusLine, "401") {
		t.Fatalf("unauth WS status=%q err=%v", statusLine, err)
	}
	_ = rawConn.Close()
	if len(env.mockDocker.spawns(t)) != 0 {
		t.Fatal("spawn occurred on unauthorized WebSocket")
	}

	conn, err := tlsDialForTest(env.proxy.ListenAddr(), env.tlsConfig(t, "127.0.0.1"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_, _ = io.WriteString(conn, websocketRequest(env.proxy.ListenAddr(), basicAuthForTest(testAuthUser, testAuthPass), false))
	br = bufio.NewReader(conn)
	statusLine, err = br.ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(statusLine, "101") {
		t.Fatalf("WS status = %q", statusLine)
	}
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			t.Fatal(err)
		}
		if line == "\r\n" || line == "\n" {
			break
		}
	}
	if err := writeMaskedWSClientFrame(conn, 1, []byte("hello-over-ws")); err != nil {
		t.Fatal(err)
	}
	payload, opcode, err := readWSFrame(br)
	if err != nil {
		t.Fatalf("read WS echo: %v", err)
	}
	if opcode != 1 || string(payload) != "hello-over-ws" {
		t.Fatalf("WS echo opcode=%d payload=%q", opcode, string(payload))
	}
	if err := writeMaskedWSClientFrame(conn, 8, nil); err != nil {
		t.Fatal(err)
	}
	_ = conn.Close()
	env.waitChildrenZero(t, 2*time.Second)
	env.assertNoSpawnPIDsAlive(t)
	reqs := env.upstream.recorded()
	if len(reqs) == 0 || reqs[len(reqs)-1].Path != "/ws" {
		t.Fatalf("upstream did not observe WS request: %+v", reqs)
	}
	wsReq := reqs[len(reqs)-1]
	if wsReq.Header.Get("Authorization") != env.upstream.expectedAuthHeader() {
		t.Fatalf("WS upstream auth = %q", wsReq.Header.Get("Authorization"))
	}
	if wsReq.Header.Get("Upgrade") != "websocket" {
		t.Fatalf("WS Upgrade header lost: %q", wsReq.Header.Get("Upgrade"))
	}
	env.assertNoSecretInSpawns(t)
}

func TestProxyCancellationAndResponseHeaderTimeout(t *testing.T) {
	env := newTestProxyEnv(t, nil, Timeouts{
		ResponseHeaderTimeout: 250 * time.Millisecond,
		IdleConnTimeout:       200 * time.Millisecond,
		ChildCloseGrace:       80 * time.Millisecond,
		ChildKillWait:         500 * time.Millisecond,
	})
	client := env.client(t)

	ctx, cancel := context.WithCancel(context.Background())
	req := env.newRequest(t, http.MethodGet, "/slow", nil).WithContext(ctx)
	reqDone := make(chan error, 1)
	go func() {
		resp, err := client.Do(req)
		if resp != nil {
			closeBody(resp)
		}
		reqDone <- err
	}()
	select {
	case <-env.upstream.slowStarted:
	case <-time.After(2 * time.Second):
		t.Fatal("upstream slow request did not start")
	}
	cancel()
	select {
	case err := <-reqDone:
		if err == nil {
			t.Fatal("expected cancellation error")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("canceled request did not return")
	}
	env.waitChildrenZero(t, 2*time.Second)
	select {
	case <-env.upstream.slowDone:
	case <-time.After(2 * time.Second):
		t.Fatal("upstream request was not canceled")
	}

	ctx2, cancel2 := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel2()
	req2 := env.newRequest(t, http.MethodGet, "/slow", nil).WithContext(ctx2)
	resp, err := client.Do(req2)
	if err != nil {
		t.Fatalf("timeout request failed: %v", err)
	}
	closeBody(resp)
	if resp.StatusCode != http.StatusBadGateway {
		t.Fatalf("ResponseHeaderTimeout status = %d, want 502", resp.StatusCode)
	}
	env.waitChildrenZero(t, 2*time.Second)
	env.assertNoSpawnPIDsAlive(t)
	env.assertNoSecretInSpawns(t)
}

func TestProxyClientAndChildLimits(t *testing.T) {
	// Client connection limit: raw TCP clients beyond the limit are closed immediately.
	env := newTestProxyEnv(t, func(c *Config) {
		c.MaxClientConnections = 2
		c.MaxChildProcesses = 2
	}, DefaultTimeouts())
	addr := env.proxy.ListenAddr()
	c1, err := net.DialTimeout("tcp4", addr, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer c1.Close()
	c2, err := net.DialTimeout("tcp4", addr, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer c2.Close()
	time.Sleep(100 * time.Millisecond)
	c3, err := net.DialTimeout("tcp4", addr, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	_ = c3.SetReadDeadline(time.Now().Add(400 * time.Millisecond))
	buf := make([]byte, 1)
	if _, err := c3.Read(buf); err == nil {
		t.Fatal("third raw client connection was not closed by limit")
	}
	_ = c3.Close()
	if len(env.mockDocker.spawns(t)) != 0 {
		t.Fatal("raw connections spawned children")
	}

	// Child process limit: requests beyond max children wait in Transport instead of spawning.
	env2 := newTestProxyEnv(t, func(c *Config) {
		c.MaxClientConnections = 4
		c.MaxChildProcesses = 2
	}, Timeouts{
		ResponseHeaderTimeout: 3 * time.Second,
		IdleConnTimeout:       200 * time.Millisecond,
		ChildCloseGrace:       100 * time.Millisecond,
		ChildKillWait:         1 * time.Second,
	})
	client := env2.client(t)
	ctx1, cancel1 := context.WithCancel(context.Background())
	ctx2, cancel2 := context.WithCancel(context.Background())
	ctx3, cancel3 := context.WithCancel(context.Background())
	defer cancel1()
	defer cancel2()
	defer cancel3()
	errs := make(chan error, 3)
	startReq := func(ctx context.Context) {
		req := env2.newRequest(t, http.MethodGet, "/hold", nil).WithContext(ctx)
		resp, err := client.Do(req)
		if resp != nil {
			closeBody(resp)
		}
		errs <- err
	}
	go startReq(ctx1)
	go startReq(ctx2)
	deadline := time.Now().Add(3 * time.Second)
	for len(env2.mockDocker.spawns(t)) < 2 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if len(env2.mockDocker.spawns(t)) != 2 {
		t.Fatalf("expected 2 child spawns, got %d", len(env2.mockDocker.spawns(t)))
	}
	go startReq(ctx3)
	time.Sleep(250 * time.Millisecond)
	if got := len(env2.mockDocker.spawns(t)); got > 2 {
		t.Fatalf("spawned more children than limit: %d", got)
	}
	if env2.proxy.children.activeCount() > 2 {
		t.Fatalf("active children exceeded limit: %d", env2.proxy.children.activeCount())
	}
	cancel1()
	cancel2()
	cancel3()
	for i := 0; i < 3; i++ {
		select {
		case <-errs:
		case <-time.After(3 * time.Second):
			t.Fatal("limited requests did not finish after cancellation")
		}
	}
	env2.waitChildrenZero(t, 3*time.Second)
	env2.assertNoSpawnPIDsAlive(t)
}

func TestProxyShutdownClosesActiveWebSocket(t *testing.T) {
	env := newTestProxyEnv(t, nil, Timeouts{
		ResponseHeaderTimeout: 2 * time.Second,
		IdleConnTimeout:       200 * time.Millisecond,
		ChildCloseGrace:       80 * time.Millisecond,
		ChildKillWait:         600 * time.Millisecond,
	})
	conn, err := tlsDialForTest(env.proxy.ListenAddr(), env.tlsConfig(t, "127.0.0.1"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_, _ = io.WriteString(conn, websocketRequest(env.proxy.ListenAddr(), basicAuthForTest(testAuthUser, testAuthPass), false))
	br := bufio.NewReader(conn)
	statusLine, err := br.ReadString('\n')
	if err != nil || !strings.Contains(statusLine, "101") {
		t.Fatalf("WS status=%q err=%v", statusLine, err)
	}
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			t.Fatal(err)
		}
		if line == "\r\n" || line == "\n" {
			break
		}
	}
	if err := writeMaskedWSClientFrame(conn, 1, []byte("still-open")); err != nil {
		t.Fatal(err)
	}
	payload, opcode, err := readWSFrame(br)
	if err != nil || opcode != 1 || string(payload) != "still-open" {
		t.Fatalf("WS echo before shutdown: %q opcode=%d err=%v", string(payload), opcode, err)
	}
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if err := env.proxy.Shutdown(shutdownCtx); err != nil {
		t.Fatalf("Shutdown with active WebSocket failed: %v", err)
	}
	env.waitChildrenZero(t, 2*time.Second)
	env.assertNoSpawnPIDsAlive(t)
	_ = conn.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	if _, err := br.ReadByte(); err == nil {
		t.Fatal("WebSocket client connection remained readable after shutdown")
	}
}

func TestProxyIdleCleanupAndShutdownWithActiveSSE(t *testing.T) {
	env := newTestProxyEnv(t, nil, Timeouts{
		ResponseHeaderTimeout: 2 * time.Second,
		IdleConnTimeout:       150 * time.Millisecond,
		ChildCloseGrace:       80 * time.Millisecond,
		ChildKillWait:         600 * time.Millisecond,
	})
	client := env.client(t)
	resp, err := client.Do(env.newRequest(t, http.MethodGet, "/api/info", nil))
	if err != nil {
		t.Fatal(err)
	}
	closeBody(resp)
	env.waitChildrenZero(t, 2*time.Second)
	env.assertNoSpawnPIDsAlive(t)

	serverURL := env.serverURL
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	req := env.newRequest(t, http.MethodGet, "/api/event", nil).WithContext(ctx)
	resp, err = client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	br := bufio.NewReader(resp.Body)
	line, err := br.ReadString('\n')
	if err != nil || !strings.Contains(line, "event-one") {
		t.Fatalf("active SSE first line=%q err=%v", line, err)
	}
	start := time.Now()
	shutdownCtx, shutdownCancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer shutdownCancel()
	if err := env.proxy.Shutdown(shutdownCtx); err != nil {
		t.Fatalf("Shutdown with active SSE failed: %v", err)
	}
	if time.Since(start) > 2*time.Second {
		t.Fatalf("Shutdown took too long: %v", time.Since(start))
	}
	if env.proxy.children.activeCount() != 0 {
		t.Fatalf("active children after shutdown = %d", env.proxy.children.activeCount())
	}
	env.assertNoSpawnPIDsAlive(t)
	_ = resp.Body.Close()
	if conn, err := net.DialTimeout("tcp4", strings.TrimPrefix(serverURL, "https://"), 300*time.Millisecond); err == nil {
		_ = conn.Close()
		t.Fatal("listener still open after shutdown")
	}
	_ = serverURL
}

var tlsConfigNoRoots = tls.Config{ServerName: "127.0.0.1", MinVersion: tls.VersionTLS12}

func basicAuthForTest(user, pass string) string {
	return "Basic " + base64.StdEncoding.EncodeToString([]byte(user+":"+pass))
}

func websocketRequest(addr, auth string, omitAuth bool) string {
	var b strings.Builder
	b.WriteString("GET /ws HTTP/1.1\r\n")
	b.WriteString("Host: " + addr + "\r\n")
	if !omitAuth {
		b.WriteString("Authorization: " + auth + "\r\n")
	}
	b.WriteString("Connection: Upgrade\r\n")
	b.WriteString("Upgrade: websocket\r\n")
	b.WriteString("Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n")
	b.WriteString("Sec-WebSocket-Version: 13\r\n\r\n")
	return b.String()
}

func tlsDialForTest(addr string, cfg *tls.Config) (net.Conn, error) {
	dialer := &net.Dialer{Timeout: 2 * time.Second}
	return tls.DialWithDialer(dialer, "tcp4", addr, cfg)
}
