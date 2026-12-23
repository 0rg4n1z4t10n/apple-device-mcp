package frontdoor

import (
	"context"
	"io"
	"log"
	"os"
	"path/filepath"
	"strings"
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

func waitFor(t *testing.T, what string, f func() bool) {
	for i := 0; i < 200; i++ {
		if f() {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", what)
}

func TestQuickTunnelFindsAndReportsNewAddress(t *testing.T) {
	dir := t.TempDir()
	// Like cloudflared: the address is in a box on stderr; each start gets a new one; it exits.
	counter := filepath.Join(dir, "n")
	bin := script(t, dir, "cloudflared", `echo "$@" > `+dir+`/args
n=$(cat `+counter+` 2>/dev/null || echo 0); n=$((n+1)); echo $n > `+counter+`
echo "INF Requesting new quick Tunnel on trycloudflare.com..." >&2
echo "INF |  https://word-word-$n.trycloudflare.com  |" >&2
sleep 1
`)
	hook := script(t, dir, "hook", `echo "$APPLE_DEVICE_TUNNEL_PUBLIC_URL" >> `+dir+`/hook-out`)
	r := &Runner{
		Config: Config{Kind: CloudflareQuick, Command: bin, Publish: &Publish{Command: []string{hook}}},
		Target: "127.0.0.1:7461", Dir: dir, Log: log.New(io.Discard, "", 0),
	}
	if err := r.Config.Validate(); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go r.Run(ctx)
	read := func(name string) string { b, _ := os.ReadFile(filepath.Join(dir, name)); return string(b) }
	waitFor(t, "first address", func() bool { return read("public-url") == "https://word-word-1.trycloudflare.com\n" })
	waitFor(t, "address after restart", func() bool { return read("public-url") == "https://word-word-2.trycloudflare.com\n" })
	waitFor(t, "hook for both", func() bool {
		return strings.Contains(read("hook-out"), "word-word-1") && strings.Contains(read("hook-out"), "word-word-2")
	})
	if a := read("args"); !strings.Contains(a, "--url http://127.0.0.1:7461") || !strings.Contains(a, "--no-autoupdate") {
		t.Fatalf("cloudflared args = %s", a)
	}
	st, err := LoadState(dir)
	if err != nil || !strings.HasSuffix(st.Published, ".trycloudflare.com") {
		t.Fatalf("state = %+v %v", st, err)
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
		{Kind: CloudflareQuick, Publish: &Publish{}},
	}
	for _, c := range bad {
		if c.Validate() == nil {
			t.Errorf("%+v passed", c)
		}
	}
}
