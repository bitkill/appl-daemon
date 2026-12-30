package main

import (
	"bufio"
	"bytes"
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"testing"

	"tailscale.com/ipn/ipnstate"
)

// The proxy passes the token and path through, and streams events as they are
// sent instead of waiting for the response to end.
func TestProxy(t *testing.T) {
	release := make(chan struct{})
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer secret" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		if r.URL.Path != "/mcp" || !strings.HasPrefix(r.Host, "127.0.0.1:") {
			t.Errorf("got path %q, host %q", r.URL.Path, r.Host)
		}
		w.Header().Set("Content-Type", "text/event-stream")
		io.WriteString(w, "data: 1\n")
		w.(http.Flusher).Flush()
		<-release
	}))
	defer backend.Close()
	defer close(release)
	target, _ := url.Parse(backend.URL)
	port, _ := strconv.Atoi(target.Port())
	front := httptest.NewServer(newProxy(port))
	defer front.Close()

	response, err := http.Get(front.URL + "/mcp")
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	if response.StatusCode != http.StatusUnauthorized {
		t.Fatalf("without a token: got %d", response.StatusCode)
	}

	request, _ := http.NewRequest("GET", front.URL+"/mcp", nil)
	request.Header.Set("Authorization", "Bearer secret")
	response, err = http.DefaultClient.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	line, err := bufio.NewReader(response.Body).ReadString('\n')
	if line != "data: 1\n" || err != nil {
		t.Fatalf("got %q, %v", line, err)
	}
}

func TestEvents(t *testing.T) {
	const address = "https://appl-daemon.example.ts.net/mcp"
	for _, test := range []struct {
		status  ipnstate.Status
		address string
		want    event
	}{
		{ipnstate.Status{BackendState: "NoState"}, "", event{State: "starting"}},
		{ipnstate.Status{BackendState: "NeedsLogin"}, "", event{State: "starting"}},
		{ipnstate.Status{BackendState: "NeedsLogin", AuthURL: "https://x/a/1"}, "", event{State: "needsLogin", URL: "https://x/a/1"}},
		{ipnstate.Status{BackendState: "NeedsMachineAuth"}, "", event{State: "needsApproval"}},
		{ipnstate.Status{BackendState: "Running"}, "", event{State: "starting"}},
		{ipnstate.Status{BackendState: "Running"}, address, event{State: "connected", URL: address}},
	} {
		if got := eventFor(&test.status, test.address); got != test.want {
			t.Errorf("%s: got %+v, want %+v", test.status.BackendState, got, test.want)
		}
	}

	var out bytes.Buffer
	r := &reporter{w: &out}
	r.report(event{State: "starting"})
	r.report(event{State: "starting"})
	r.report(event{State: "connected", URL: address})
	if want := `{"state":"starting"}` + "\n" + `{"state":"connected","url":"` + address + `"}` + "\n"; out.String() != want {
		t.Errorf("got %s", out.String())
	}
}

func TestRedactor(t *testing.T) {
	var out bytes.Buffer
	redactor{&out}.Write([]byte("go to: https://login.tailscale.com/a/abc123\nhttps://control.example/a/abc123 See https://tailscale.com/s/https"))
	if got := out.String(); strings.Contains(got, "abc123") || !strings.Contains(got, "tailscale.com/s/https") {
		t.Errorf("got %q", got)
	}
}

func TestLockDir(t *testing.T) {
	dir := t.TempDir()
	unlock, err := lockDir(context.Background(), dir)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := lockDir(ctx, dir); err == nil {
		t.Error("locked twice")
	}
	unlock()
	if _, err := lockDir(context.Background(), dir); err != nil {
		t.Error(err)
	}
}
