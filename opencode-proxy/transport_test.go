package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"strings"
	"testing"
	"time"
)

func newTransportTestDialer(t *testing.T, upstreamPort, maxChildren int, mode string, timeouts Timeouts) (*bridgeDialer, *childManager, *mockDocker) {
	t.Helper()
	mock := setupMockDocker(t)
	mock.setMode(t, mode, upstreamPort)
	manager := newChildManager(maxChildren)
	dialer := &bridgeDialer{
		dockerPath:     mock.exe,
		dockerContext:  "desktop-linux",
		dockerEndpoint: expectedDockerEndpoint,
		containerID:    testContainerID,
		linuxUser:      "1000:1000",
		linuxNodePath:  "/usr/local/bin/node",
		manager:        manager,
		dialTimeout:    timeouts.DialTimeout,
		closeGrace:     timeouts.ChildCloseGrace,
		killWait:       timeouts.ChildKillWait,
	}
	if dialer.dialTimeout <= 0 {
		dialer.dialTimeout = 2 * time.Second
	}
	if dialer.closeGrace <= 0 {
		dialer.closeGrace = 100 * time.Millisecond
	}
	if dialer.killWait <= 0 {
		dialer.killWait = 1 * time.Second
	}
	return dialer, manager, mock
}

func closeWrite(conn net.Conn) error {
	cw, ok := conn.(interface{ CloseWrite() error })
	if !ok {
		return errors.New("connection does not implement CloseWrite")
	}
	return cw.CloseWrite()
}

func startRawTarget(t *testing.T, handler func(net.Conn)) int {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go handler(conn)
		}
	}()
	t.Cleanup(func() { _ = ln.Close() })
	return ln.Addr().(*net.TCPAddr).Port
}

func TestTransportArgsEnvironmentAndHalfCloseEOF(t *testing.T) {
	t.Setenv("FORTIS_TEST_SECRET_SENTINEL", testAuthPass)
	t.Setenv("DOCKER_HOST", "tcp://127.0.0.1:2375")
	t.Setenv("DOCKER_CONTEXT", "evil-context")
	t.Setenv("DOCKER_CONFIG", "/tmp/evil-docker-config")
	opened := make(chan struct{})
	release := make(chan struct{})
	port := startRawTarget(t, func(conn net.Conn) {
		defer conn.Close()
		data, err := io.ReadAll(conn)
		if err != nil {
			return
		}
		close(opened)
		<-release
		_, _ = conn.Write([]byte("DELAYED_OK:" + string(data)))
	})
	dialer, manager, mock := newTransportTestDialer(t, port, 2, "normal", Timeouts{})
	conn, err := dialer.DialContext(context.Background(), "tcp", fixedUpstreamAddr)
	if err != nil {
		t.Fatalf("DialContext: %v", err)
	}
	if _, err := conn.Write([]byte("REQUEST_BODY")); err != nil {
		t.Fatal(err)
	}
	if err := closeWrite(conn); err != nil {
		t.Fatal(err)
	}
	select {
	case <-opened:
	case <-time.After(3 * time.Second):
		t.Fatal("target did not observe EOF")
	}
	close(release)
	out, err := io.ReadAll(conn)
	if err != nil {
		t.Fatal(err)
	}
	if string(out) != "DELAYED_OK:REQUEST_BODY" {
		t.Fatalf("unexpected delayed response: %q", string(out))
	}
	_ = conn.Close()
	deadline := time.Now().Add(2 * time.Second)
	for manager.activeCount() != 0 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if manager.activeCount() != 0 {
		t.Fatalf("active child count = %d", manager.activeCount())
	}

	spawns := mock.spawns(t)
	if len(spawns) != 1 {
		t.Fatalf("expected 1 spawn, got %d", len(spawns))
	}
	wantArgs, _ := json.Marshal([]string{"--host", expectedDockerEndpoint, "exec", "-i", "--user", "1000:1000", testContainerID, "/usr/local/bin/node", "-e", fixedNodeEvalArg})
	var gotArgs []string
	gotArgs = spawns[0].Args
	wantText := string(wantArgs)
	gotText, _ := json.Marshal(gotArgs)
	if string(gotText) != wantText {
		t.Fatalf("unexpected docker args:\n got %s\nwant %s", gotText, wantText)
	}
	for k, v := range spawns[0].Env {
		if strings.Contains(v, testAuthPass) || strings.Contains(v, testOpenCodePass) {
			t.Fatalf("secret leaked in child env %s", k)
		}
		if k == "FORTIS_TEST_SECRET_SENTINEL" {
			t.Fatal("unrelated secret environment inherited by docker child")
		}
		if strings.EqualFold(k, "DOCKER_HOST") || strings.EqualFold(k, "DOCKER_CONTEXT") || strings.EqualFold(k, "DOCKER_CONFIG") {
			t.Fatalf("Docker environment override inherited by child: %s", k)
		}
	}
	if processExists(spawns[0].PID) {
		t.Fatalf("child pid %d still alive", spawns[0].PID)
	}
}

func TestTransportLargePayloadAndAbruptDisconnect(t *testing.T) {
	port := startRawTarget(t, func(conn net.Conn) {
		defer conn.Close()
		data, _ := io.ReadAll(conn)
		_, _ = conn.Write(data)
	})
	dialer, manager, _ := newTransportTestDialer(t, port, 4, "normal", Timeouts{})
	conn, err := dialer.DialContext(context.Background(), "tcp", fixedUpstreamAddr)
	if err != nil {
		t.Fatal(err)
	}
	payload := bytes.Repeat([]byte("0123456789abcdef"), 1<<17) // 2 MiB
	done := make(chan error, 1)
	go func() {
		_, err := conn.Write(payload)
		if err != nil {
			done <- err
			return
		}
		done <- closeWrite(conn)
	}()
	got := make([]byte, len(payload))
	if _, err := io.ReadFull(conn, got); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, payload) {
		t.Fatal("large payload mismatch")
	}
	_ = conn.Close()
	deadline := time.Now().Add(2 * time.Second)
	for manager.activeCount() != 0 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if manager.activeCount() != 0 {
		t.Fatalf("active after large payload = %d", manager.activeCount())
	}

	// Abrupt close without half-close.
	port2 := startRawTarget(t, func(conn net.Conn) {
		defer conn.Close()
		time.Sleep(5 * time.Second)
	})
	dialer2, manager2, mock2 := newTransportTestDialer(t, port2, 2, "normal", Timeouts{})
	conn2, err := dialer2.DialContext(context.Background(), "tcp", fixedUpstreamAddr)
	if err != nil {
		t.Fatal(err)
	}
	_ = conn2.Close()
	deadline = time.Now().Add(3 * time.Second)
	for manager2.activeCount() != 0 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if manager2.activeCount() != 0 {
		t.Fatalf("active after abrupt close = %d", manager2.activeCount())
	}
	for _, s := range mock2.spawns(t) {
		if processExists(s.PID) {
			t.Fatalf("mock child %d leaked", s.PID)
		}
	}
}

func TestTransportChildLimitHangCleanupAndExitFailure(t *testing.T) {
	dialer, manager, mock := newTransportTestDialer(t, 1, 2, "hang", Timeouts{ChildCloseGrace: 80 * time.Millisecond, ChildKillWait: 500 * time.Millisecond})
	c1, err := dialer.DialContext(context.Background(), "tcp", fixedUpstreamAddr)
	if err != nil {
		t.Fatal(err)
	}
	c2, err := dialer.DialContext(context.Background(), "tcp", fixedUpstreamAddr)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := dialer.DialContext(context.Background(), "tcp", fixedUpstreamAddr); !errors.Is(err, errChildLimit) {
		t.Fatalf("expected child limit error, got %v", err)
	}
	if manager.activeCount() != 2 {
		t.Fatalf("active count = %d", manager.activeCount())
	}
	start := time.Now()
	_ = c1.Close()
	if time.Since(start) > 2*time.Second {
		t.Fatalf("Close took too long: %v", time.Since(start))
	}
	deadline := time.Now().Add(2 * time.Second)
	for manager.activeCount() != 1 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if manager.activeCount() != 1 {
		t.Fatalf("active after close = %d", manager.activeCount())
	}
	// A slot was released; another dial must succeed.
	c3, err := dialer.DialContext(context.Background(), "tcp", fixedUpstreamAddr)
	if err != nil {
		t.Fatalf("dial after release: %v", err)
	}
	_ = c2.Close()
	_ = c3.Close()
	deadline = time.Now().Add(3 * time.Second)
	for manager.activeCount() != 0 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if manager.activeCount() != 0 {
		t.Fatalf("hang children not cleaned: %d", manager.activeCount())
	}
	for _, s := range mock.spawns(t) {
		if processExists(s.PID) {
			t.Fatalf("hang child %d still alive", s.PID)
		}
	}

	exitDialer, exitManager, exitMock := newTransportTestDialer(t, 1, 1, "exit", Timeouts{})
	ec, err := exitDialer.DialContext(context.Background(), "tcp", fixedUpstreamAddr)
	if err != nil {
		t.Fatal(err)
	}
	_ = ec.Close()
	deadline = time.Now().Add(2 * time.Second)
	for exitManager.activeCount() != 0 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if exitManager.activeCount() != 0 {
		t.Fatal("exit child not reclaimed")
	}
	for _, s := range exitMock.spawns(t) {
		if processExists(s.PID) {
			t.Fatalf("exit child %d leaked", s.PID)
		}
	}

	closedDialer, closedManager, _ := newTransportTestDialer(t, 1, 1, "normal", Timeouts{})
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if err := closedManager.shutdown(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := closedDialer.DialContext(context.Background(), "tcp", fixedUpstreamAddr); !errors.Is(err, errDialerClosed) {
		t.Fatalf("expected dialer closed, got %v", err)
	}
	if _, err := os.Stat("/proc/self"); err != nil {
		t.Fatal(err)
	}
}
