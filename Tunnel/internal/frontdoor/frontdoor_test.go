package frontdoor

import (
	"context"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func script(t *testing.T, dir, name, body string) string {
	p := filepath.Join(dir, name)
	if err := os.WriteFile(p, []byte("#!/bin/sh\n"+body), 0o755); err != nil {
		t.Fatal(err)
	}
	return p
}

type fakeGitHub struct {
	mu   sync.Mutex
	vars map[string]string
	auth []string
	srv  *httptest.Server
}

func newGitHub(t *testing.T) *fakeGitHub {
	g := &fakeGitHub{vars: map[string]string{}}
	g.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		g.mu.Lock()
		defer g.mu.Unlock()
		g.auth = append(g.auth, r.Header.Get("Authorization"))
		var b struct{ Name, Value string }
		_ = json.NewDecoder(r.Body).Decode(&b)
		switch {
		case r.Method == "PATCH" && strings.HasSuffix(r.URL.Path, "/actions/variables/TUNNEL_URL"):
			if _, ok := g.vars[b.Name]; !ok {
				http.Error(w, "{}", 404)
				return
			}
			g.vars[b.Name] = b.Value
			w.WriteHeader(204)
		case r.Method == "POST" && r.URL.Path == "/repos/o/r/actions/variables":
			g.vars[b.Name] = b.Value
			w.WriteHeader(201)
		default:
			http.Error(w, "unexpected "+r.Method+" "+r.URL.Path, 400)
		}
	}))
	t.Cleanup(g.srv.Close)
	return g
}

func (g *fakeGitHub) get(name string) string {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.vars[name]
}

func waitFor(t *testing.T, what string, f func() bool) {
	for i := 0; i < 200; i++ {
		if f() {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", what)
}

func TestQuickTunnelFindsAndRepublishesAddress(t *testing.T) {
	dir := t.TempDir()
	gh := newGitHub(t)
	_ = os.WriteFile(filepath.Join(dir, "gh-token"), []byte("tok123\n"), 0o600)
	// Like cloudflared: the address is in a box on stderr; each start gets a new one; it exits.
	counter := filepath.Join(dir, "n")
	bin := script(t, dir, "cloudflared", `echo "$@" > `+dir+`/args
n=$(cat `+counter+` 2>/dev/null || echo 0); n=$((n+1)); echo $n > `+counter+`
echo "INF Requesting new quick Tunnel on trycloudflare.com..." >&2
echo "INF |  https://word-word-$n.trycloudflare.com  |" >&2
sleep 1
`)
	var mu sync.Mutex
	var seen []string
	r := &Runner{
		Config: Config{Kind: CloudflareQuick, Command: bin, Publish: &Publish{
			GitHubVariable: "o/r/TUNNEL_URL", GitHubTokenFile: filepath.Join(dir, "gh-token"), GitHubAPI: gh.srv.URL,
		}},
		Target: "127.0.0.1:7461", Dir: dir, Log: log.New(io.Discard, "", 0),
		OnURL: func(u string) { mu.Lock(); seen = append(seen, u); mu.Unlock() },
	}
	if err := r.Config.Validate(); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go r.Run(ctx)
	waitFor(t, "first address", func() bool { return gh.get("TUNNEL_URL") == "https://word-word-1.trycloudflare.com" })
	waitFor(t, "address after restart", func() bool { return gh.get("TUNNEL_URL") == "https://word-word-2.trycloudflare.com" })
	args, _ := os.ReadFile(filepath.Join(dir, "args"))
	if !strings.Contains(string(args), "--url http://127.0.0.1:7461") || !strings.Contains(string(args), "--no-autoupdate") {
		t.Fatalf("cloudflared args = %s", args)
	}
	st, err := LoadState(dir)
	if err != nil || !strings.HasSuffix(st.Published, ".trycloudflare.com") {
		t.Fatalf("state = %+v %v", st, err)
	}
	if gh.auth[0] != "Bearer tok123" {
		t.Fatalf("auth = %v", gh.auth)
	}
}

func TestNamedTunnelWithToken(t *testing.T) {
	dir := t.TempDir()
	_ = os.WriteFile(filepath.Join(dir, "cf-token"), []byte("eyTOKEN\n"), 0o600)
	bin := script(t, dir, "cloudflared", `echo "$TUNNEL_TOKEN $@" > `+dir+`/args; sleep 5`)
	hook := script(t, dir, "hook", `echo "$APPLE_DEVICE_TUNNEL_PUBLIC_URL" > `+dir+`/hook-out`)
	r := &Runner{Config: Config{Kind: CloudflareNamed, Command: bin, Hostname: "devices.example.com", TokenFile: filepath.Join(dir, "cf-token"),
		Publish: &Publish{Command: []string{hook}}}, Target: "127.0.0.1:7461", Dir: dir, Log: log.New(io.Discard, "", 0)}
	if err := r.Config.Validate(); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go r.Run(ctx)
	waitFor(t, "hook", func() bool {
		b, _ := os.ReadFile(filepath.Join(dir, "hook-out"))
		return strings.TrimSpace(string(b)) == "https://devices.example.com"
	})
	waitFor(t, "args", func() bool {
		b, _ := os.ReadFile(filepath.Join(dir, "args"))
		return strings.HasPrefix(string(b), "eyTOKEN tunnel --no-autoupdate --config") && strings.Contains(string(b), " run")
	})
	if !r.State().Running {
		t.Fatal("not running")
	}
}

func TestTailscaleFunnel(t *testing.T) {
	dir := t.TempDir()
	bin := script(t, dir, "tailscale", `case "$1" in
status) echo '{"Self":{"DNSName":"pedros-mac.tail1234.ts.net."}}';;
funnel) echo "$@" > `+dir+`/args; echo "Available on the internet:"; echo "https://pedros-mac.tail1234.ts.net:8443/"; sleep 5;;
esac`)
	r := &Runner{Config: Config{Kind: TailscaleFunnel, Command: bin, HTTPSPort: 8443}, Target: "127.0.0.1:7461", Dir: dir, Log: log.New(io.Discard, "", 0)}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go r.Run(ctx)
	waitFor(t, "url", func() bool { return r.State().URL == "https://pedros-mac.tail1234.ts.net:8443" })
	b, _ := os.ReadFile(filepath.Join(dir, "args"))
	if strings.TrimSpace(string(b)) != "funnel --https=8443 http://127.0.0.1:7461" {
		t.Fatalf("args = %s", b)
	}
}

func TestValidate(t *testing.T) {
	bad := []Config{
		{Kind: "ngrok"},
		{Kind: CloudflareNamed},
		{Kind: CloudflareNamed, Hostname: "h"},
		{Kind: TailscaleFunnel, HTTPSPort: 80},
		{Kind: CloudflareQuick, Publish: &Publish{GitHubVariable: "o/r"}},
	}
	for _, c := range bad {
		if c.Validate() == nil {
			t.Errorf("%+v passed", c)
		}
	}
}
