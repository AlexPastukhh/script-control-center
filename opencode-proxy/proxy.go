package main

import (
	"context"
	"crypto/tls"
	"encoding/base64"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"sync"
	"time"
)

type Timeouts struct {
	ReadHeaderTimeout     time.Duration
	ServerIdleTimeout     time.Duration
	ResponseHeaderTimeout time.Duration
	IdleConnTimeout       time.Duration
	DialTimeout           time.Duration
	ChildCloseGrace       time.Duration
	ChildKillWait         time.Duration
	MaxHeaderBytes        int
}

func DefaultTimeouts() Timeouts {
	return Timeouts{
		ReadHeaderTimeout:     10 * time.Second,
		ServerIdleTimeout:     60 * time.Second,
		ResponseHeaderTimeout: 15 * time.Second,
		IdleConnTimeout:       30 * time.Second,
		DialTimeout:           5 * time.Second,
		ChildCloseGrace:       300 * time.Millisecond,
		ChildKillWait:         2 * time.Second,
		MaxHeaderBytes:        1 << 20,
	}
}

type Proxy struct {
	cfg      Config
	timeouts Timeouts
	logger   *log.Logger

	auth               *authenticator
	openCodeAuthHeader string
	targetURL          *url.URL
	children           *childManager
	transport          *http.Transport
	reverseProxy       *httputil.ReverseProxy
	listener           *limitedListener
	server             *http.Server
	rootCtx            context.Context
	rootCancel         context.CancelFunc
	serveErr           chan error
	shutdownOnce       sync.Once
}

func NewProxy(cfg Config, timeouts Timeouts, logger *log.Logger) (*Proxy, error) {
	cfg.applyDefaults()
	if err := cfg.Validate(); err != nil {
		return nil, err
	}
	if err := validateRegularFile("dockerPath", cfg.DockerPath); err != nil {
		return nil, err
	}
	if logger == nil {
		logger = log.New(io.Discard, "", 0)
	}
	if timeouts.ReadHeaderTimeout <= 0 {
		timeouts.ReadHeaderTimeout = 10 * time.Second
	}
	if timeouts.ServerIdleTimeout <= 0 {
		timeouts.ServerIdleTimeout = 60 * time.Second
	}
	if timeouts.ResponseHeaderTimeout <= 0 {
		timeouts.ResponseHeaderTimeout = 15 * time.Second
	}
	if timeouts.IdleConnTimeout <= 0 {
		timeouts.IdleConnTimeout = 30 * time.Second
	}
	if timeouts.DialTimeout <= 0 {
		timeouts.DialTimeout = 5 * time.Second
	}
	if timeouts.ChildCloseGrace <= 0 {
		timeouts.ChildCloseGrace = 300 * time.Millisecond
	}
	if timeouts.ChildKillWait <= 0 {
		timeouts.ChildKillWait = 2 * time.Second
	}
	if timeouts.MaxHeaderBytes <= 0 {
		timeouts.MaxHeaderBytes = 1 << 20
	}

	targetURL, err := url.Parse(fixedUpstreamURL)
	if err != nil {
		return nil, errors.New("fixed upstream URL is invalid")
	}
	children := newChildManager(cfg.MaxChildProcesses)
	dialer := &bridgeDialer{
		dockerPath:     cfg.DockerPath,
		dockerContext:  cfg.DockerContext,
		dockerEndpoint: cfg.DockerEndpoint,
		containerID:    cfg.ContainerID,
		linuxUser:      cfg.LinuxUser,
		linuxNodePath:  cfg.LinuxNodePath,
		manager:        children,
		dialTimeout:    timeouts.DialTimeout,
		closeGrace:     timeouts.ChildCloseGrace,
		killWait:       timeouts.ChildKillWait,
	}
	transport := &http.Transport{
		Proxy:                 nil,
		DialContext:           dialer.DialContext,
		DisableCompression:    true,
		ForceAttemptHTTP2:     false,
		MaxIdleConns:          2,
		MaxIdleConnsPerHost:   2,
		MaxConnsPerHost:       cfg.MaxChildProcesses,
		IdleConnTimeout:       timeouts.IdleConnTimeout,
		ResponseHeaderTimeout: timeouts.ResponseHeaderTimeout,
		ExpectContinueTimeout: time.Second,
	}
	openCodeHeader := "Basic " + base64.StdEncoding.EncodeToString([]byte(openCodeUsername+":"+cfg.OpenCodePassword))
	p := &Proxy{
		cfg:                cfg,
		timeouts:           timeouts,
		logger:             logger,
		auth:               newAuthenticator(cfg.AuthUsername, cfg.AuthPassword),
		openCodeAuthHeader: openCodeHeader,
		targetURL:          targetURL,
		children:           children,
		transport:          transport,
	}
	p.rootCtx, p.rootCancel = context.WithCancel(context.Background())
	p.reverseProxy = &httputil.ReverseProxy{
		Rewrite: func(pr *httputil.ProxyRequest) {
			pr.SetURL(targetURL)
			pr.Out.Host = targetURL.Host
			pr.Out.Header.Del("Authorization")
			pr.Out.Header.Del("Proxy-Authorization")
			pr.Out.Header.Set("Authorization", openCodeHeader)
		},
		Transport:     transport,
		FlushInterval: -1,
		ErrorLog:      logger,
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, err error) {
			// Do not log request headers, credentials, query strings or raw transport errors.
			p.logger.Printf("PROXY_UPSTREAM_ERROR")
			w.Header().Set("Cache-Control", "no-store")
			http.Error(w, "Bad Gateway", http.StatusBadGateway)
		},
	}
	return p, nil
}

func (p *Proxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if !p.auth.authorized(r) {
		w.Header().Set("WWW-Authenticate", `Basic realm="Fortis OpenCode Proxy", charset="UTF-8"`)
		w.Header().Set("Cache-Control", "no-store")
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = io.WriteString(w, "Unauthorized\n")
		return
	}
	// Use the original ResponseWriter so ReverseProxy retains Hijacker/Flusher/ResponseController.
	p.reverseProxy.ServeHTTP(w, r)
}

func (p *Proxy) Start() error {
	tlsConfig, err := LoadServerTLSConfig(p.cfg.TLSCAFile, p.cfg.TLSCertFile, p.cfg.TLSKeyFile)
	if err != nil {
		return err
	}
	rawListener, err := net.Listen("tcp4", p.cfg.ListenAddr)
	if err != nil {
		return err
	}
	limited := newLimitedListener(rawListener, p.cfg.MaxClientConnections)
	tlsListener := tls.NewListener(limited, tlsConfig)
	p.listener = limited
	p.server = &http.Server{
		Handler:           p,
		TLSConfig:         tlsConfig,
		ReadHeaderTimeout: p.timeouts.ReadHeaderTimeout,
		IdleTimeout:       p.timeouts.ServerIdleTimeout,
		// WriteTimeout is deliberately zero: SSE and WebSocket streams are long-lived.
		WriteTimeout:   0,
		MaxHeaderBytes: p.timeouts.MaxHeaderBytes,
		ErrorLog:       p.logger,
		BaseContext: func(net.Listener) context.Context {
			return p.rootCtx
		},
		TLSNextProto: make(map[string]func(*http.Server, *tls.Conn, http.Handler)),
	}
	p.serveErr = make(chan error, 1)
	go func() {
		err := p.server.Serve(tlsListener)
		p.serveErr <- err
	}()
	return nil
}

func (p *Proxy) ListenAddr() string {
	if p.listener == nil {
		return ""
	}
	return p.listener.Addr().String()
}

func (p *Proxy) ServeErrors() <-chan error {
	return p.serveErr
}

func (p *Proxy) Shutdown(ctx context.Context) error {
	var result error
	p.shutdownOnce.Do(func() {
		p.rootCancel()
		p.transport.CloseIdleConnections()

		childDone := make(chan error, 1)
		go func() {
			childDone <- p.children.shutdown(ctx)
		}()

		var serverErr error
		if p.server != nil {
			serverErr = p.server.Shutdown(ctx)
		}
		if p.server != nil {
			_ = p.server.Close()
		}
		if p.listener != nil {
			p.listener.CloseAllClients()
			_ = p.listener.Close()
		}
		childErr := <-childDone
		if serverErr != nil && !errors.Is(serverErr, http.ErrServerClosed) {
			result = serverErr
		} else if childErr != nil {
			result = childErr
		}
	})
	return result
}
