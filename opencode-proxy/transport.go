package main

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"sync"
	"sync/atomic"
	"time"
)

// The Node relay code is fixed. It is passed to docker exec as a Base64 eval argument and never
// interpreted by a shell. The destination 127.0.0.1:4096 inside the container is fixed too.
const fixedNodeRelaySource = `const net=require('net');
const s=net.connect(4096,'127.0.0.1');
s.on('connect',()=>{process.stdin.pipe(s);s.pipe(process.stdout);});
s.on('error',()=>{process.exitCode=1;try{process.stdin.destroy();}catch(e){}try{process.stdout.end();}catch(e){}s.destroy();});
process.stdin.on('end',()=>{try{s.end();}catch(e){}});
process.stdin.on('error',()=>{try{s.destroy();}catch(e){}});
`

var (
	errChildLimit     = errors.New("upstream child process limit reached")
	errDialerClosed   = errors.New("upstream dialer is closed")
	errDialTimeout    = errors.New("upstream child spawn timed out")
	errUnexpectedAddr = errors.New("unexpected upstream address")
)

func fixedNodeEvalArgument() string {
	b64 := base64.StdEncoding.EncodeToString([]byte(fixedNodeRelaySource))
	return "eval(Buffer.from('" + b64 + "','base64').toString('utf8'))"
}

var fixedNodeEvalArg = fixedNodeEvalArgument()

// childEnvironment builds an allowlist environment for docker.exe. It intentionally excludes the
// Go process's secret variables and all unrelated environment. The independent Windows password and
// the OpenCode password are never placed in this environment.
func childEnvironment() []string {
	allowed := []string{
		"PATH", "Path", "HOME", "USER", "LOGNAME",
		"SystemRoot", "windir", "ComSpec", "SystemDrive",
		"USERPROFILE", "LOCALAPPDATA", "APPDATA", "ProgramData",
		"ProgramFiles", "ProgramFiles(x86)", "CommonProgramFiles",
		"TEMP", "TMP",
	}
	seen := make(map[string]bool, len(allowed))
	out := make([]string, 0, len(allowed))
	for _, name := range allowed {
		value, ok := os.LookupEnv(name)
		if !ok || value == "" {
			continue
		}
		key := stringsToLowerASCII(name)
		if seen[key] {
			continue
		}
		seen[key] = true
		out = append(out, name+"="+value)
	}
	return out
}

func stringsToLowerASCII(s string) string {
	b := []byte(s)
	for i, c := range b {
		if c >= 'A' && c <= 'Z' {
			b[i] = c + ('a' - 'A')
		}
	}
	return string(b)
}

type childManager struct {
	mu      sync.Mutex
	max     int
	nextID  uint64
	active  map[uint64]*bridgeConn
	closing bool
	spawned atomic.Uint64
}

func newChildManager(max int) *childManager {
	return &childManager{max: max, active: make(map[uint64]*bridgeConn)}
}

func (m *childManager) reserve() (uint64, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closing {
		return 0, errDialerClosed
	}
	if len(m.active) >= m.max {
		return 0, errChildLimit
	}
	m.nextID++
	id := m.nextID
	m.active[id] = nil
	return id, nil
}

func (m *childManager) attach(id uint64, conn *bridgeConn) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closing {
		return false
	}
	if _, ok := m.active[id]; !ok {
		return false
	}
	m.active[id] = conn
	return true
}

func (m *childManager) remove(id uint64) {
	m.mu.Lock()
	delete(m.active, id)
	m.mu.Unlock()
}

func (m *childManager) isClosing() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.closing
}

func (m *childManager) activeCount() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return len(m.active)
}

func (m *childManager) snapshot() []*bridgeConn {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]*bridgeConn, 0, len(m.active))
	for _, c := range m.active {
		if c != nil {
			out = append(out, c)
		}
	}
	return out
}

func (m *childManager) shutdown(ctx context.Context) error {
	m.mu.Lock()
	m.closing = true
	conns := make([]*bridgeConn, 0, len(m.active))
	for _, c := range m.active {
		if c != nil {
			conns = append(conns, c)
		}
	}
	m.mu.Unlock()

	for _, c := range conns {
		go c.Close()
	}

	ticker := time.NewTicker(25 * time.Millisecond)
	defer ticker.Stop()
	for {
		// Close connections attached while shutdown was starting.
		for _, c := range m.snapshot() {
			go c.Close()
		}
		if m.activeCount() == 0 {
			return nil
		}
		select {
		case <-ctx.Done():
			for _, c := range m.snapshot() {
				c.forceKill()
			}
			deadline := time.Now().Add(2 * time.Second)
			for m.activeCount() > 0 && time.Now().Before(deadline) {
				time.Sleep(20 * time.Millisecond)
			}
			if m.activeCount() == 0 {
				return nil
			}
			return ctx.Err()
		case <-ticker.C:
		}
	}
}

type bridgeDialer struct {
	dockerPath     string
	dockerContext  string
	dockerEndpoint string
	containerID    string
	linuxUser      string
	linuxNodePath  string
	manager        *childManager
	dialTimeout    time.Duration
	closeGrace     time.Duration
	killWait       time.Duration
}

func (d *bridgeDialer) dockerArgs() []string {
	return []string{
		"--host", d.dockerEndpoint,
		"exec",
		"-i",
		"--user", d.linuxUser,
		d.containerID,
		d.linuxNodePath,
		"-e", fixedNodeEvalArg,
	}
}

func (d *bridgeDialer) DialContext(ctx context.Context, network, addr string) (net.Conn, error) {
	if addr != fixedUpstreamAddr || (network != "tcp" && network != "tcp4") {
		return nil, errUnexpectedAddr
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if d.manager.isClosing() {
		return nil, errDialerClosed
	}
	dialCtx, cancel := context.WithTimeout(ctx, d.dialTimeout)
	defer cancel()
	if err := dialCtx.Err(); err != nil {
		if errors.Is(err, context.DeadlineExceeded) {
			return nil, errDialTimeout
		}
		return nil, err
	}

	id, err := d.manager.reserve()
	if err != nil {
		return nil, err
	}
	bc, err := d.spawn(id)
	if err != nil {
		d.manager.remove(id)
		return nil, err
	}
	if !d.manager.attach(id, bc) {
		go bc.Close()
		return nil, errDialerClosed
	}
	d.manager.spawned.Add(1)
	if err := dialCtx.Err(); err != nil {
		go bc.Close()
		if errors.Is(err, context.DeadlineExceeded) {
			return nil, errDialTimeout
		}
		return nil, err
	}
	return bc, nil
}

func (d *bridgeDialer) spawn(id uint64) (*bridgeConn, error) {
	cmd := exec.Command(d.dockerPath, d.dockerArgs()...)
	cmd.Env = childEnvironment()
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, fmt.Errorf("stdin pipe: %w", err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdin.Close()
		return nil, fmt.Errorf("stdout pipe: %w", err)
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		_ = stdin.Close()
		_ = stdout.Close()
		return nil, fmt.Errorf("stderr pipe: %w", err)
	}
	if err := cmd.Start(); err != nil {
		_ = stdin.Close()
		_ = stdout.Close()
		_ = stderr.Close()
		return nil, fmt.Errorf("spawn docker exec: %w", err)
	}
	local, remote := net.Pipe()
	bc := &bridgeConn{
		id:          id,
		manager:     d.manager,
		local:       local,
		remote:      remote,
		cmd:         cmd,
		stdin:       stdin,
		stdout:      stdout,
		stderr:      stderr,
		closeGrace:  d.closeGrace,
		killWait:    d.killWait,
		stopCh:      make(chan struct{}),
		writeCh:     make(chan writeRequest),
		stdinClosed: make(chan struct{}),
		done:        make(chan struct{}),
	}
	bc.startPumps()
	return bc, nil
}

type writeRequest struct {
	data []byte
	ack  chan writeResult
}

type writeResult struct {
	n   int
	err error
}

type bridgeConn struct {
	id      uint64
	manager *childManager
	local   net.Conn
	remote  net.Conn
	cmd     *exec.Cmd
	stdin   io.WriteCloser
	stdout  io.ReadCloser
	stderr  io.ReadCloser

	closeGrace time.Duration
	killWait   time.Duration

	stopCh         chan struct{}
	stopOnce       sync.Once
	writeCh        chan writeRequest
	writeMu        sync.Mutex
	writeClosed    bool
	deadlineMu     sync.Mutex
	writeDeadline  time.Time
	stdinCloseOnce sync.Once
	stdinClosed    chan struct{}
	closeOnce      sync.Once
	done           chan struct{}
	forceKilled    atomic.Bool
}

func (bc *bridgeConn) startPumps() {
	stdoutDone := make(chan struct{})
	stderrDone := make(chan struct{})
	writeDone := make(chan struct{})

	go func() {
		defer close(stderrDone)
		_, _ = io.Copy(io.Discard, bc.stderr)
		_ = bc.stderr.Close()
	}()

	// child stdout -> response side of the in-process pipe
	go func() {
		defer close(stdoutDone)
		buf := make([]byte, 32*1024)
		for {
			n, rerr := bc.stdout.Read(buf)
			if n > 0 {
				if _, werr := bc.remote.Write(buf[:n]); werr != nil {
					break
				}
			}
			if rerr != nil {
				break
			}
		}
		bc.closeWriteChannel()
		bc.closeStdin()
		_ = bc.remote.Close()
		_ = bc.stdout.Close()
	}()

	// HTTP/WS client request bytes -> child stdin. Each Write waits for the bytes to be handed
	// to the OS pipe; CloseWrite closes writeCh only after all previous Writes finish, so EOF
	// cannot overtake request data.
	go func() {
		defer close(writeDone)
		for {
			select {
			case req, ok := <-bc.writeCh:
				if !ok {
					bc.closeStdin()
					return
				}
				n, err := bc.stdin.Write(req.data)
				select {
				case req.ack <- writeResult{n: n, err: err}:
				default:
				}
				if err != nil {
					bc.closeStdin()
				}
			case <-bc.stopCh:
				bc.closeStdin()
				return
			}
		}
	}()

	go func() {
		<-stdoutDone
		<-stderrDone
		<-writeDone
		_ = bc.cmd.Wait()
		bc.closeStdin()
		_ = bc.remote.Close()
		_ = bc.local.Close()
		_ = bc.stdout.Close()
		_ = bc.stderr.Close()
		bc.manager.remove(bc.id)
		close(bc.done)
	}()
}

func (bc *bridgeConn) closeWriteChannel() {
	bc.writeMu.Lock()
	defer bc.writeMu.Unlock()
	if !bc.writeClosed {
		bc.writeClosed = true
		close(bc.writeCh)
	}
}

func (bc *bridgeConn) closeStdin() {
	bc.stdinCloseOnce.Do(func() {
		_ = bc.stdin.Close()
		close(bc.stdinClosed)
	})
}

func (bc *bridgeConn) stopSignal() {
	bc.stopOnce.Do(func() {
		close(bc.stopCh)
	})
}

func (bc *bridgeConn) forceKill() {
	bc.stopSignal()
	bc.closeStdin()
	_ = bc.local.Close()
	_ = bc.remote.Close()
	if bc.cmd != nil && bc.cmd.Process != nil && !bc.forceKilled.Swap(true) {
		_ = bc.cmd.Process.Kill()
	}
	_ = bc.stdout.Close()
	_ = bc.stderr.Close()
}

func (bc *bridgeConn) Close() error {
	bc.closeOnce.Do(func() {
		bc.stopSignal()
		bc.closeWriteChannel()
		bc.closeStdin()
		_ = bc.local.Close()
		_ = bc.remote.Close()
		grace := bc.closeGrace
		if grace <= 0 {
			grace = 250 * time.Millisecond
		}
		select {
		case <-bc.done:
		case <-time.After(grace):
			bc.forceKill()
			wait := bc.killWait
			if wait <= 0 {
				wait = 2 * time.Second
			}
			select {
			case <-bc.done:
			case <-time.After(wait):
			}
		}
	})
	return nil
}

func (bc *bridgeConn) CloseWrite() error {
	bc.closeWriteChannel()
	select {
	case <-bc.stdinClosed:
		return nil
	case <-bc.done:
		return nil
	case <-bc.stopCh:
		return io.ErrClosedPipe
	}
}

func (bc *bridgeConn) Read(p []byte) (int, error) {
	return bc.local.Read(p)
}

func (bc *bridgeConn) Write(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	data := append([]byte(nil), p...)
	req := writeRequest{data: data, ack: make(chan writeResult, 1)}

	bc.writeMu.Lock()
	defer bc.writeMu.Unlock()
	if bc.writeClosed {
		return 0, io.ErrClosedPipe
	}

	var deadlineCh <-chan time.Time
	var timer *time.Timer
	bc.deadlineMu.Lock()
	deadline := bc.writeDeadline
	bc.deadlineMu.Unlock()
	if !deadline.IsZero() {
		d := time.Until(deadline)
		if d <= 0 {
			return 0, os.ErrDeadlineExceeded
		}
		timer = time.NewTimer(d)
		defer timer.Stop()
		deadlineCh = timer.C
	}

	select {
	case bc.writeCh <- req:
	case <-bc.stopCh:
		return 0, io.ErrClosedPipe
	case <-deadlineCh:
		return 0, os.ErrDeadlineExceeded
	}
	select {
	case res := <-req.ack:
		return res.n, res.err
	case <-bc.stopCh:
		return 0, io.ErrClosedPipe
	case <-deadlineCh:
		return 0, os.ErrDeadlineExceeded
	}
}

func (bc *bridgeConn) LocalAddr() net.Addr {
	return bc.local.LocalAddr()
}

func (bc *bridgeConn) RemoteAddr() net.Addr {
	return bc.local.RemoteAddr()
}

func (bc *bridgeConn) SetDeadline(t time.Time) error {
	bc.deadlineMu.Lock()
	bc.writeDeadline = t
	bc.deadlineMu.Unlock()
	return bc.local.SetDeadline(t)
}

func (bc *bridgeConn) SetReadDeadline(t time.Time) error {
	return bc.local.SetReadDeadline(t)
}

func (bc *bridgeConn) SetWriteDeadline(t time.Time) error {
	bc.deadlineMu.Lock()
	bc.writeDeadline = t
	bc.deadlineMu.Unlock()
	return nil
}
