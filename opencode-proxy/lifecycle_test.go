package main

import (
	"bytes"
	"context"
	"encoding/json"
	"log"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func writeStopFile(t *testing.T, path string, value any) {
	t.Helper()
	var data []byte
	switch v := value.(type) {
	case string:
		data = []byte(v)
	case []byte:
		data = v
	default:
		var err error
		data, err = json.Marshal(v)
		if err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
}

func TestStopRequestBindingAndStaleRejection(t *testing.T) {
	dir := t.TempDir()
	validPath := filepath.Join(dir, "proxy-"+testInstanceID+".stop")
	pid := 424242

	cases := []struct {
		name       string
		path       string
		instanceID string
		pid        int
		write      any
		wantOK     bool
		wantErr    bool
	}{
		{"exact match", validPath, testInstanceID, pid, StopRequest{1, testInstanceID, pid, "stop"}, true, false},
		{"wrong instance", validPath, testInstanceID, pid, StopRequest{1, strings.Repeat("c", 64), pid, "stop"}, false, false},
		{"wrong pid", validPath, testInstanceID, pid, StopRequest{1, testInstanceID, pid + 1, "stop"}, false, false},
		{"wrong action", validPath, testInstanceID, pid, StopRequest{1, testInstanceID, pid, "kill"}, false, false},
		{"wrong schema", validPath, testInstanceID, pid, StopRequest{2, testInstanceID, pid, "stop"}, false, false},
		{"unknown field", validPath, testInstanceID, pid, `{"schemaVersion":1,"instanceId":"` + testInstanceID + `","pid":424242,"action":"stop","extra":1}`, false, true},
		{"malformed", validPath, testInstanceID, pid, `{"schemaVersion":1`, false, true},
		{"trailing object", validPath, testInstanceID, pid, `{"schemaVersion":1,"instanceId":"` + testInstanceID + `","pid":424242,"action":"stop"} {}`, false, true},
		{"empty", validPath, testInstanceID, pid, "", false, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_ = os.Remove(tc.path)
			writeStopFile(t, tc.path, tc.write)
			ok, err := ReadStopRequest(tc.path, tc.instanceID, tc.pid)
			if ok != tc.wantOK || (err != nil) != tc.wantErr {
				t.Fatalf("ReadStopRequest ok=%v err=%v wantOK=%v wantErr=%v", ok, err, tc.wantOK, tc.wantErr)
			}
		})
	}

	missing := filepath.Join(dir, "missing.stop")
	ok, err := ReadStopRequest(missing, testInstanceID, pid)
	if ok || err != nil {
		t.Fatalf("missing stop file should be ignored: ok=%v err=%v", ok, err)
	}

	link := filepath.Join(dir, "link.stop")
	if err := os.Symlink(validPath, link); err != nil {
		t.Skipf("symlink unavailable: %v", err)
	}
	if ok, err := ReadStopRequest(link, testInstanceID, pid); ok || err == nil {
		t.Fatalf("symlink stop file must be rejected: ok=%v err=%v", ok, err)
	}

	tooLarge := filepath.Join(dir, "large.stop")
	if err := os.WriteFile(tooLarge, bytes.Repeat([]byte("a"), maxStopRequestBytes+1), 0o600); err != nil {
		t.Fatal(err)
	}
	if ok, err := ReadStopRequest(tooLarge, testInstanceID, pid); ok || err == nil {
		t.Fatalf("oversized stop file must be rejected: ok=%v err=%v", ok, err)
	}
}

func TestValidateStopRequestPathAbsent(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "proxy-"+testInstanceID+".stop")
	if err := ValidateStopRequestPathAbsent(path); err != nil {
		t.Fatalf("missing path rejected: %v", err)
	}
	if err := os.WriteFile(path, []byte("stale"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := ValidateStopRequestPathAbsent(path); err == nil {
		t.Fatal("existing stop path accepted at startup")
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(dir, "link.stop")
	if err := os.Symlink(path, link); err != nil {
		t.Skipf("symlink unavailable: %v", err)
	}
	if err := ValidateStopRequestPathAbsent(link); err == nil {
		t.Fatal("symlink stop path accepted at startup")
	}
}

func TestStopRequestWatcherOnlySignalsExactInstanceAndRemovesFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "proxy-"+testInstanceID+".stop")
	pid := os.Getpid()
	var logs bytes.Buffer
	logger := log.New(&logs, "test: ", 0)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	ch := WaitForStopRequest(ctx, path, testInstanceID, pid, 10*time.Millisecond, logger)

	for _, bad := range []any{
		StopRequest{1, strings.Repeat("d", 64), pid, "stop"},
		StopRequest{1, testInstanceID, pid + 1, "stop"},
		StopRequest{1, testInstanceID, pid, "other"},
		`{"instanceId":"` + testInstanceID + `"}`,
	} {
		_ = os.Remove(path)
		writeStopFile(t, path, bad)
		select {
		case <-ch:
			t.Fatalf("wrong stop request signaled shutdown: %#v", bad)
		case <-time.After(40 * time.Millisecond):
		}
	}

	_ = os.Remove(path)
	writeStopFile(t, path, StopRequest{1, testInstanceID, pid, "stop"})
	select {
	case <-ch:
	case <-time.After(2 * time.Second):
		t.Fatal("exact stop request did not signal")
	}
	if _, err := os.Lstat(path); !os.IsNotExist(err) {
		t.Fatalf("valid stop request was not removed: %v", err)
	}
	if strings.Contains(logs.String(), testAuthPass) || strings.Contains(logs.String(), testOpenCodePass) {
		t.Fatal("watcher logs contained secrets")
	}
}

func TestStopRequestWatcherCancellationDoesNotSignal(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "proxy-"+testInstanceID+".stop")
	ctx, cancel := context.WithCancel(context.Background())
	ch := WaitForStopRequest(ctx, path, testInstanceID, os.Getpid(), 10*time.Millisecond, nil)
	cancel()
	select {
	case _, ok := <-ch:
		if ok {
			t.Fatal("canceled watcher signaled")
		}
	case <-time.After(time.Second):
		t.Fatal("watcher did not stop on cancel")
	}
}
