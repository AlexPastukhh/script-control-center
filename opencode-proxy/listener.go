package main

import (
	"net"
	"sync"
)

// limitedListener bounds accepted client connections at the TCP listener. Excess connections are
// closed immediately, before any TLS handshake or HTTP parser work. It also tracks accepted
// connections, including hijacked WebSocket connections, so shutdown can close them explicitly.
type limitedListener struct {
	net.Listener
	sem    chan struct{}
	mu     sync.Mutex
	active map[*trackedConn]struct{}
	closed bool
}

type trackedConn struct {
	net.Conn
	once    sync.Once
	release func()
}

func newLimitedListener(inner net.Listener, max int) *limitedListener {
	return &limitedListener{
		Listener: inner,
		sem:      make(chan struct{}, max),
		active:   make(map[*trackedConn]struct{}),
	}
}

func (l *limitedListener) Accept() (net.Conn, error) {
	for {
		raw, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		select {
		case l.sem <- struct{}{}:
			l.mu.Lock()
			if l.closed {
				l.mu.Unlock()
				<-l.sem
				_ = raw.Close()
				return nil, net.ErrClosed
			}
			tc := &trackedConn{Conn: raw}
			tc.release = func() {
				l.mu.Lock()
				delete(l.active, tc)
				l.mu.Unlock()
				<-l.sem
			}
			l.active[tc] = struct{}{}
			l.mu.Unlock()
			return tc, nil
		default:
			_ = raw.Close()
		}
	}
}

func (l *limitedListener) Close() error {
	l.mu.Lock()
	l.closed = true
	l.mu.Unlock()
	return l.Listener.Close()
}

func (l *limitedListener) CloseAllClients() {
	l.mu.Lock()
	conns := make([]*trackedConn, 0, len(l.active))
	for c := range l.active {
		conns = append(conns, c)
	}
	l.mu.Unlock()
	for _, c := range conns {
		_ = c.Close()
	}
}

func (l *limitedListener) ActiveConnections() int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return len(l.active)
}

func (c *trackedConn) Close() error {
	var closeErr error
	c.once.Do(func() {
		c.release()
		closeErr = c.Conn.Close()
	})
	return closeErr
}
