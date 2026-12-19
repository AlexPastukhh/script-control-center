package main

import (
	"strings"
	"testing"
)

func TestConfigValidation(t *testing.T) {
	valid := Config{
		ListenAddr:           "127.0.0.1:14096",
		DockerPath:           "/usr/bin/docker",
		DockerContext:        "desktop-linux",
		DockerEndpoint:       expectedDockerEndpoint,
		ContainerID:          testContainerID,
		LinuxUser:            "1000:1000",
		LinuxNodePath:        "/usr/local/bin/node",
		AuthUsername:         "opencode",
		AuthPassword:         testAuthPass,
		OpenCodePassword:     testOpenCodePass,
		TLSCAFile:            "/tmp/ca.crt",
		TLSCertFile:          "/tmp/server.crt",
		TLSKeyFile:           "/tmp/server.key",
		InstanceID:           testInstanceID,
		StopRequestFile:      "/tmp/proxy-" + testInstanceID + ".stop",
		MaxClientConnections: 8,
		MaxChildProcesses:    8,
	}
	if err := valid.Validate(); err != nil {
		t.Fatalf("valid config rejected: %v", err)
	}

	tests := []struct {
		name   string
		mutate func(*Config)
		want   string
	}{
		{"wildcard listener", func(c *Config) { c.ListenAddr = "0.0.0.0:14096" }, "127.0.0.1"},
		{"ipv6 listener", func(c *Config) { c.ListenAddr = "[::1]:14096" }, "127.0.0.1"},
		{"wrong docker context", func(c *Config) { c.DockerContext = "default" }, "desktop-linux"},
		{"wrong docker endpoint scheme", func(c *Config) { c.DockerEndpoint = "tcp://127.0.0.1:2375" }, "npipe"},
		{"wrong docker endpoint", func(c *Config) { c.DockerEndpoint = "npipe:////./pipe/otherEngine" }, "dockerDesktopLinuxEngine"},
		{"bad container id", func(c *Config) { c.ContainerID = "abc" }, "64 lowercase hex"},
		{"uppercase container id", func(c *Config) { c.ContainerID = strings.Repeat("A", 64) }, "64 lowercase hex"},
		{"bad uid", func(c *Config) { c.LinuxUser = "1000" }, "UID:GID"},
		{"path traversal", func(c *Config) { c.LinuxNodePath = "/usr/../bin/node" }, "clean absolute"},
		{"relative docker", func(c *Config) { c.DockerPath = "docker.exe" }, "absolute path"},
		{"short windows password", func(c *Config) { c.AuthPassword = "short" }, "at least 16"},
		{"same passwords", func(c *Config) { c.OpenCodePassword = c.AuthPassword }, "must differ"},
		{"control in password", func(c *Config) { c.AuthPassword = "0123456789abcdef\nxxxx" }, "control"},
		{"empty opencode password", func(c *Config) { c.OpenCodePassword = "" }, "openCodePassword"},
		{"too many clients", func(c *Config) { c.MaxClientConnections = maxAllowedClientConnections + 1 }, "maxClientConnections"},
		{"children > clients", func(c *Config) { c.MaxClientConnections = 2; c.MaxChildProcesses = 3 }, "must not exceed"},
		{"relative tls ca", func(c *Config) { c.TLSCAFile = "ca.crt" }, "absolute path"},
		{"relative tls", func(c *Config) { c.TLSCertFile = "server.crt" }, "absolute path"},
		{"bad instance id", func(c *Config) { c.InstanceID = "abc" }, "64 lowercase hex"},
		{"uppercase instance id", func(c *Config) { c.InstanceID = strings.Repeat("B", 64) }, "64 lowercase hex"},
		{"relative stop file", func(c *Config) { c.StopRequestFile = "proxy-" + testInstanceID + ".stop" }, "absolute path"},
		{"stop file not bound", func(c *Config) { c.StopRequestFile = "/tmp/proxy-other.stop" }, "bound to instanceId"},
		{"stop file traversal", func(c *Config) { c.StopRequestFile = "/tmp/../proxy-" + testInstanceID + ".stop" }, "clean absolute path"},
		{"stop file too long", func(c *Config) { c.StopRequestFile = "/tmp/" + strings.Repeat("a", 2050) + "/proxy-" + testInstanceID + ".stop" }, "too long"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			cfg := valid
			tc.mutate(&cfg)
			err := cfg.Validate()
			if err == nil {
				t.Fatalf("expected rejection")
			}
			if !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("error %q does not contain %q", err.Error(), tc.want)
			}
		})
	}
}

func TestReadConfigDefaultsAndStrictJSON(t *testing.T) {
	valid := `{
		"listenAddr":"127.0.0.1:14096",
		"dockerPath":"/usr/bin/docker",
		"dockerContext":"desktop-linux",
		"dockerEndpoint":"` + expectedDockerEndpoint + `",
		"containerId":"` + testContainerID + `",
		"linuxUser":"1000:1000",
		"linuxNodePath":"/usr/local/bin/node",
		"authUsername":"opencode",
		"authPassword":"` + testAuthPass + `",
		"openCodePassword":"` + testOpenCodePass + `",
		"tlsCAFile":"/tmp/ca.crt",
		"tlsCertFile":"/tmp/server.crt",
		"tlsKeyFile":"/tmp/server.key",
		"instanceId":"` + testInstanceID + `",
		"stopRequestFile":"/tmp/proxy-` + testInstanceID + `.stop"
	}`
	cfg, err := ReadConfig(strings.NewReader(valid))
	if err != nil {
		t.Fatalf("ReadConfig defaults failed: %v", err)
	}
	if cfg.MaxClientConnections != defaultMaxClientConnections || cfg.MaxChildProcesses != defaultMaxClientConnections {
		t.Fatalf("defaults not applied: %+v", cfg)
	}
	if _, err := ReadConfig(strings.NewReader(valid + ` {}`)); err == nil {
		t.Fatal("trailing JSON accepted")
	}
	withUnknown := strings.Replace(valid, `"listenAddr"`, `"upstream":"http://evil"`+","+`"listenAddr"`, 1)
	if _, err := ReadConfig(strings.NewReader(withUnknown)); err == nil {
		t.Fatal("unknown config field accepted")
	}
}
