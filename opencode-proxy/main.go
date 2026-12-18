package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"time"
)

func main() {
	initTLSDir := flag.String("init-tls", "", "create/load local TLS material in this absolute directory and exit")
	generatePassword := flag.Bool("generate-password", false, "print one new independent Windows password and exit")
	flag.Parse()
	if flag.NArg() != 0 {
		fmt.Fprintln(os.Stderr, "fortis-opencode-proxy: unexpected arguments")
		os.Exit(2)
	}

	if *generatePassword {
		password, err := GenerateIndependentPassword()
		if err != nil {
			fmt.Fprintln(os.Stderr, "fortis-opencode-proxy: password generation failed:", err)
			os.Exit(1)
		}
		fmt.Println(password)
		return
	}

	if *initTLSDir != "" {
		info, err := InitTLSFiles(*initTLSDir)
		if err != nil {
			fmt.Fprintln(os.Stderr, "fortis-opencode-proxy: TLS initialization failed:", err)
			os.Exit(1)
		}
		fmt.Printf("TLS_CA_PATH=%s\n", info.CAPath)
		fmt.Printf("TLS_CERT_PATH=%s\n", info.CertPath)
		fmt.Printf("TLS_KEY_PATH=%s\n", info.KeyPath)
		fmt.Printf("TLS_CA_DER_SHA256=%s\n", info.CADERSHA256)
		fmt.Printf("TLS_CA_PEM_SHA256=%s\n", info.CAPEMFileSHA256)
		fmt.Printf("TLS_CA_THUMBPRINT=%s\n", info.CAThumbprint)
		return
	}

	cfg, err := ReadConfig(os.Stdin)
	if err != nil {
		fmt.Fprintln(os.Stderr, "fortis-opencode-proxy: configuration rejected:", err)
		os.Exit(1)
	}
	if err := ValidateStopRequestPathAbsent(cfg.StopRequestFile); err != nil {
		fmt.Fprintln(os.Stderr, "fortis-opencode-proxy: stop request state rejected:", err)
		os.Exit(1)
	}
	logger := log.New(os.Stderr, "fortis-opencode-proxy: ", log.LstdFlags)
	proxy, err := NewProxy(cfg, DefaultTimeouts(), logger)
	if err != nil {
		fmt.Fprintln(os.Stderr, "fortis-opencode-proxy: startup rejected:", err)
		os.Exit(1)
	}
	if err := proxy.Start(); err != nil {
		fmt.Fprintln(os.Stderr, "fortis-opencode-proxy: listen/TLS startup failed:", err)
		os.Exit(1)
	}
	fmt.Printf("PROXY_READY listen=https://%s maxClientConnections=%d maxChildProcesses=%d\n",
		proxy.ListenAddr(), cfg.MaxClientConnections, cfg.MaxChildProcesses)

	sigCtx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	defer stop()
	controlCtx, cancelControl := context.WithCancel(sigCtx)
	defer cancelControl()
	stopRequested := WaitForStopRequest(controlCtx, cfg.StopRequestFile, cfg.InstanceID, os.Getpid(), 200*time.Millisecond, logger)

	exitCode := 0
	select {
	case <-sigCtx.Done():
		fmt.Println("PROXY_STOPPING signal")
	case <-stopRequested:
		fmt.Println("PROXY_STOPPING control")
	case err := <-proxy.ServeErrors():
		if err != nil {
			fmt.Fprintln(os.Stderr, "fortis-opencode-proxy: server stopped:", err)
			exitCode = 1
		}
	}

	shutdownCtx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	if err := proxy.Shutdown(shutdownCtx); err != nil {
		fmt.Fprintln(os.Stderr, "fortis-opencode-proxy: shutdown incomplete:", err)
		exitCode = 1
	} else {
		fmt.Println("PROXY_STOPPED")
	}
	os.Exit(exitCode)
}
