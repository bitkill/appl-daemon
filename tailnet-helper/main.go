// tailnet-helper joins a tailnet as its own device, using Tailscale's tsnet
// library, and forwards HTTPS requests from that tailnet to the appl-daemon
// MCP server on this Mac. It never uses Funnel, so nothing is public, and it
// passes the Authorization header through: the server checks the token.
//
// Protocol with the app (Sources/appl-daemon/Tailnet.swift):
//
//   - The app passes -port, -state-dir and -hostname.
//   - stdout carries one JSON object per line, one for each change of state:
//     {"state":"starting"}
//     {"state":"needsLogin","url":"https://login.tailscale.com/a/..."}
//     {"state":"needsApproval"}
//     {"state":"connected","url":"https://appl-daemon.<tailnet>.ts.net/mcp"}
//     {"state":"error","message":"..."}
//     After "error" the helper exits with status 1.
//   - stderr carries log lines, without login URLs.
//   - The helper runs until its stdin closes, so it also stops if the app
//     crashes. SIGTERM and SIGINT stop it too. The device stays logged in.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/envknob"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tsnet"
)

type event struct {
	State   string `json:"state"`
	URL     string `json:"url,omitempty"`
	Message string `json:"message,omitempty"`
}

// reporter writes events to w, leaving out repeats.
type reporter struct {
	mu   sync.Mutex
	w    io.Writer
	last event
}

func (r *reporter) report(e event) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if e == r.last {
		return
	}
	r.last = e
	json.NewEncoder(r.w).Encode(e)
}

func main() {
	port := flag.Int("port", 0, "local port of the MCP server on 127.0.0.1")
	stateDir := flag.String("state-dir", "", "directory for this device's keys and state")
	hostname := flag.String("hostname", "appl-daemon", "device name in the tailnet")
	flag.Parse()
	if *port < 1 || *port > 65535 || *stateDir == "" || flag.NArg() > 0 {
		flag.Usage()
		os.Exit(2)
	}

	log.SetOutput(redactor{os.Stderr})
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	go func() {
		io.Copy(io.Discard, os.Stdin)
		stop()
	}()

	out := &reporter{w: os.Stdout}
	if err := run(ctx, out, *port, *stateDir, *hostname); err != nil && ctx.Err() == nil {
		log.Printf("error: %v", err)
		out.report(event{State: "error", Message: err.Error()})
		os.Exit(1)
	}
}

// run serves the tailnet until ctx ends or something fails.
func run(ctx context.Context, out *reporter, port int, stateDir, hostname string) error {
	out.report(event{State: "starting"})
	unlock, err := lockDir(ctx, stateDir)
	if err != nil {
		return err
	}
	defer unlock()

	// tsnet otherwise uploads its backend log, which contains login URLs, to
	// Tailscale.
	envknob.SetNoLogsNoSupport()
	server := &tsnet.Server{Dir: stateDir, Hostname: hostname, UserLogf: log.Printf}
	defer closeWithin(server, 4*time.Second)
	if err := server.Start(); err != nil {
		return err
	}
	client, err := server.LocalClient()
	if err != nil {
		return err
	}

	address := make(chan string, 1)
	failed := make(chan error, 3)
	go func() { failed <- serve(ctx, server, client, port, address) }()
	go func() { failed <- watch(ctx, client, out, address) }()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case err := <-failed:
		return err
	}
}

// serve waits for the device to be connected, sends the address on address
// once it can be used, and then forwards requests.
func serve(ctx context.Context, server *tsnet.Server, client *local.Client, port int, address chan<- string) error {
	// Fails if the tailnet has no MagicDNS or HTTPS certificates.
	listener, err := server.ListenTLS("tcp", ":443")
	if err != nil {
		return err
	}
	domains := server.CertDomains()
	if len(domains) == 0 {
		return errors.New("the tailnet gave this device no HTTPS name")
	}
	// Get the certificate now, so that a problem shows here and not as a
	// failed connection on another device. It is cached in the state directory.
	certCtx, cancel := context.WithTimeout(ctx, 3*time.Minute)
	defer cancel()
	if _, _, err := client.CertPair(certCtx, domains[0]); err != nil {
		return fmt.Errorf("could not get an HTTPS certificate for %s: %w", domains[0], err)
	}
	address <- "https://" + domains[0] + "/mcp"
	proxy := &http.Server{Handler: newProxy(port), ReadHeaderTimeout: 30 * time.Second}
	return proxy.Serve(listener)
}

// newProxy forwards every request to the MCP server, unchanged except for the
// Host header. Responses are flushed as they arrive, for event streams.
func newProxy(port int) http.Handler {
	target := &url.URL{Scheme: "http", Host: net.JoinHostPort("127.0.0.1", fmt.Sprint(port))}
	return &httputil.ReverseProxy{
		Rewrite:       func(r *httputil.ProxyRequest) { r.SetURL(target) },
		Transport:     &http.Transport{Proxy: nil, DialContext: (&net.Dialer{Timeout: 5 * time.Second}).DialContext},
		FlushInterval: -1,
	}
}

// watch reports the device's state whenever it changes. It keeps running after
// the device is connected, because a login can expire or be revoked.
func watch(ctx context.Context, client *local.Client, out *reporter, address <-chan string) error {
	var url string
	var health []string
	var lastLogin time.Time
	for {
		select {
		case url = <-address:
		default:
		}
		status, err := client.StatusWithoutPeers(ctx)
		if err != nil {
			return err
		}
		if !slices.Equal(health, status.Health) {
			health = status.Health
			log.Printf("health: %s", strings.Join(health, "; "))
		}
		e := eventFor(status, url)
		out.report(e)

		// tsnet only asks for a login when it starts, so ask again if the login
		// ended later.
		if url != "" && status.BackendState == ipn.NeedsLogin.String() && status.AuthURL == "" &&
			time.Since(lastLogin) > time.Minute {
			lastLogin = time.Now()
			if err := client.StartLoginInteractive(ctx); err != nil {
				return err
			}
		}

		delay := time.Second
		if e.State == "connected" {
			delay = 5 * time.Second
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(delay):
		}
	}
}

// eventFor describes status. address is empty until requests can be served.
func eventFor(status *ipnstate.Status, address string) event {
	switch {
	case status.BackendState == ipn.NeedsLogin.String() && status.AuthURL != "":
		return event{State: "needsLogin", URL: status.AuthURL}
	case status.BackendState == ipn.NeedsMachineAuth.String():
		return event{State: "needsApproval"}
	case status.BackendState == ipn.Running.String() && address != "":
		return event{State: "connected", URL: address}
	default:
		return event{State: "starting"}
	}
}

// lockDir creates dir and keeps two helpers from using it at once. It waits a
// few seconds, since a helper from an app that just quit may still be stopping.
func lockDir(ctx context.Context, dir string) (unlock func(), err error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	file, err := os.OpenFile(filepath.Join(dir, "helper.lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	for deadline := time.Now().Add(6 * time.Second); ; {
		err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if err == nil {
			return func() { file.Close() }, nil
		}
		if !errors.Is(err, syscall.EWOULDBLOCK) || time.Now().After(deadline) {
			file.Close()
			return nil, fmt.Errorf("another appl-daemon is using %s: %w", dir, err)
		}
		select {
		case <-ctx.Done():
			file.Close()
			return nil, ctx.Err()
		case <-time.After(200 * time.Millisecond):
		}
	}
}

// closeWithin closes c, but does not wait longer than limit.
func closeWithin(c io.Closer, limit time.Duration) {
	done := make(chan struct{})
	go func() {
		c.Close()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(limit):
	}
}

// redactor removes login URLs from log output: anyone who opens one could add
// this device to their own tailnet.
type redactor struct{ w io.Writer }

var loginURL = regexp.MustCompile(`https?://(login\.tailscale\.com|[^\s/"]+/a)/[^\s"]*`)

func (r redactor) Write(p []byte) (int, error) {
	if _, err := r.w.Write(loginURL.ReplaceAll(p, []byte("[login URL]"))); err != nil {
		return 0, err
	}
	return len(p), nil
}
