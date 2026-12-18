package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
)

const (
	defaultListenAddr           = "127.0.0.1:14096"
	defaultMaxClientConnections = 8
	maxAllowedClientConnections = 32
	minAuthPasswordLength       = 16
	openCodeUsername            = "opencode"
	fixedUpstreamURL            = "http://127.0.0.1:4096"
	fixedUpstreamAddr           = "127.0.0.1:4096"
	expectedDockerContext       = "desktop-linux"
	expectedDockerEndpoint      = "npipe:////./pipe/dockerDesktopLinuxEngine"
)

var (
	containerIDPattern   = regexp.MustCompile(`^[0-9a-f]{64}$`)
	linuxUserPattern     = regexp.MustCompile(`^[1-9][0-9]{0,9}:[1-9][0-9]{0,9}$`)
	linuxNodePattern     = regexp.MustCompile(`^/[A-Za-z0-9._/-]+$`)
	authUserPattern      = regexp.MustCompile(`^[A-Za-z0-9._-]{1,64}$`)
	dockerContextPattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`)
	instanceIDPattern    = regexp.MustCompile(`^[0-9a-f]{64}$`)
)

// Config is supplied over stdin by the verified Windows launcher. It never comes from an HTTP
// client. ListenAddr, DockerPath, DockerContext, DockerEndpoint, ContainerID, LinuxUser,
// LinuxNodePath and TLSCAFile are resolved from the canonical Fortis Guard context; the upstream
// destination and Node relay code are fixed in Go.
type Config struct {
	ListenAddr           string `json:"listenAddr"`
	DockerPath           string `json:"dockerPath"`
	DockerContext        string `json:"dockerContext"`
	DockerEndpoint       string `json:"dockerEndpoint"`
	ContainerID          string `json:"containerId"`
	LinuxUser            string `json:"linuxUser"`
	LinuxNodePath        string `json:"linuxNodePath"`
	AuthUsername         string `json:"authUsername"`
	AuthPassword         string `json:"authPassword"`
	OpenCodePassword     string `json:"openCodePassword"`
	TLSCAFile            string `json:"tlsCAFile"`
	TLSCertFile          string `json:"tlsCertFile"`
	TLSKeyFile           string `json:"tlsKeyFile"`
	InstanceID           string `json:"instanceId"`
	StopRequestFile      string `json:"stopRequestFile"`
	MaxClientConnections int    `json:"maxClientConnections"`
	MaxChildProcesses    int    `json:"maxChildProcesses"`
}

func ReadConfig(r io.Reader) (Config, error) {
	const maxConfigBytes = 1 << 20
	var cfg Config
	dec := json.NewDecoder(io.LimitReader(r, maxConfigBytes))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&cfg); err != nil {
		return Config{}, fmt.Errorf("config decode failed: %w", err)
	}
	var extra any
	if err := dec.Decode(&extra); !errors.Is(err, io.EOF) {
		return Config{}, errors.New("config must contain exactly one JSON object")
	}
	cfg.applyDefaults()
	if err := cfg.Validate(); err != nil {
		return Config{}, err
	}
	return cfg, nil
}

func (c *Config) applyDefaults() {
	if strings.TrimSpace(c.ListenAddr) == "" {
		c.ListenAddr = defaultListenAddr
	}
	if c.AuthUsername == "" {
		c.AuthUsername = openCodeUsername
	}
	if c.MaxClientConnections == 0 {
		c.MaxClientConnections = defaultMaxClientConnections
	}
	if c.MaxChildProcesses == 0 {
		c.MaxChildProcesses = c.MaxClientConnections
	}
}

func (c Config) Validate() error {
	cfg := c
	cfg.applyDefaults()

	if err := validateLoopbackListenAddr(cfg.ListenAddr); err != nil {
		return err
	}
	if err := validateAbsolutePath("dockerPath", cfg.DockerPath); err != nil {
		return err
	}
	if cfg.DockerContext != expectedDockerContext || !dockerContextPattern.MatchString(cfg.DockerContext) {
		return errors.New("dockerContext must be exactly desktop-linux")
	}
	if err := validateDockerEndpoint(cfg.DockerEndpoint); err != nil {
		return err
	}
	if !containerIDPattern.MatchString(cfg.ContainerID) {
		return errors.New("containerId must be exactly 64 lowercase hex characters")
	}
	if !linuxUserPattern.MatchString(cfg.LinuxUser) {
		return errors.New("linuxUser must have UID:GID numeric form")
	}
	if !linuxNodePattern.MatchString(cfg.LinuxNodePath) || strings.Contains(cfg.LinuxNodePath, "..") || strings.Contains(cfg.LinuxNodePath, "//") {
		return errors.New("linuxNodePath must be a clean absolute container path")
	}
	if !authUserPattern.MatchString(cfg.AuthUsername) {
		return errors.New("authUsername is invalid")
	}
	if len(cfg.AuthPassword) < minAuthPasswordLength {
		return fmt.Errorf("authPassword must contain at least %d bytes", minAuthPasswordLength)
	}
	if strings.ContainsAny(cfg.AuthPassword, "\x00\r\n") {
		return errors.New("authPassword contains a forbidden control character")
	}
	if cfg.OpenCodePassword == "" || strings.ContainsAny(cfg.OpenCodePassword, "\x00\r\n") {
		return errors.New("openCodePassword is required and must not contain control characters")
	}
	if cfg.AuthPassword == cfg.OpenCodePassword {
		return errors.New("the independent Windows password must differ from the OpenCode password")
	}
	if err := validateAbsolutePath("tlsCAFile", cfg.TLSCAFile); err != nil {
		return err
	}
	if err := validateAbsolutePath("tlsCertFile", cfg.TLSCertFile); err != nil {
		return err
	}
	if err := validateAbsolutePath("tlsKeyFile", cfg.TLSKeyFile); err != nil {
		return err
	}
	if !instanceIDPattern.MatchString(cfg.InstanceID) {
		return errors.New("instanceId must be exactly 64 lowercase hex characters")
	}
	if err := validateStopRequestFile(cfg.StopRequestFile, cfg.InstanceID); err != nil {
		return err
	}
	if cfg.MaxClientConnections < 1 || cfg.MaxClientConnections > maxAllowedClientConnections {
		return fmt.Errorf("maxClientConnections must be between 1 and %d", maxAllowedClientConnections)
	}
	if cfg.MaxChildProcesses < 1 || cfg.MaxChildProcesses > maxAllowedClientConnections {
		return fmt.Errorf("maxChildProcesses must be between 1 and %d", maxAllowedClientConnections)
	}
	if cfg.MaxChildProcesses > cfg.MaxClientConnections {
		return errors.New("maxChildProcesses must not exceed maxClientConnections")
	}
	return nil
}

func validateLoopbackListenAddr(addr string) error {
	host, portText, err := net.SplitHostPort(addr)
	if err != nil {
		return errors.New("listenAddr must be host:port")
	}
	if host != "127.0.0.1" {
		return errors.New("listenAddr must bind only 127.0.0.1")
	}
	port, err := strconv.Atoi(portText)
	if err != nil || port < 0 || port > 65535 {
		return errors.New("listenAddr has an invalid port")
	}
	return nil
}

func validateDockerEndpoint(endpoint string) error {
	if endpoint == "" || len(endpoint) > 2048 || strings.ContainsAny(endpoint, "\x00\r\n\t ") {
		return errors.New("dockerEndpoint is invalid")
	}
	parsed, err := url.Parse(endpoint)
	if err != nil || parsed.User != nil || parsed.RawQuery != "" || parsed.Fragment != "" {
		return errors.New("dockerEndpoint must be a simple local Docker endpoint URL")
	}
	if parsed.Scheme != "npipe" || parsed.Path == "" {
		return errors.New("dockerEndpoint must use the canonical local npipe scheme")
	}
	if endpoint != expectedDockerEndpoint {
		return errors.New("dockerEndpoint must be exactly npipe:////./pipe/dockerDesktopLinuxEngine")
	}
	return nil
}

func validateAbsolutePath(name, value string) error {
	if value == "" || strings.ContainsAny(value, "\x00\r\n") {
		return fmt.Errorf("%s is required and must not contain control characters", name)
	}
	if !filepath.IsAbs(value) {
		return fmt.Errorf("%s must be an absolute path", name)
	}
	return nil
}

func validateStopRequestFile(value, instanceID string) error {
	if len(value) > 2048 {
		return errors.New("stopRequestFile is too long")
	}
	if err := validateAbsolutePath("stopRequestFile", value); err != nil {
		return err
	}
	clean := filepath.Clean(value)
	if clean != value {
		return errors.New("stopRequestFile must be a clean absolute path")
	}
	for _, part := range strings.FieldsFunc(filepath.ToSlash(value), func(r rune) bool { return r == '/' }) {
		if part == ".." {
			return errors.New("stopRequestFile must not contain traversal")
		}
	}
	if filepath.Base(value) != "proxy-"+instanceID+".stop" {
		return errors.New("stopRequestFile basename must be bound to instanceId")
	}
	return nil
}

func validateRegularFile(name, path string) error {
	info, err := os.Lstat(path)
	if err != nil {
		return fmt.Errorf("%s is unavailable: %w", name, err)
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("%s must not be a symlink", name)
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("%s must be a regular file", name)
	}
	return nil
}
