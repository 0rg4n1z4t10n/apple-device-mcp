// Package frontdoor gives the host a public address without opening ports: it runs and watches
// cloudflared (a named or a quick Cloudflare tunnel) or Tailscale Funnel, learns the address,
// and reports it: `host status`, a plain-text file holding only the address, and an optional
// command of the user's own that runs whenever the address changes.
//
// The front door only carries bytes. Sessions are end-to-end encrypted to the host key, so
// Cloudflare and Tailscale see ciphertext and can't impersonate the host.
package frontdoor

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

// Kinds of front door.
const (
	CloudflareNamed = "cloudflare-named" // stable hostname on the user's Cloudflare zone
	CloudflareQuick = "cloudflare-quick" // no account; a new *.trycloudflare.com address each start
	TailscaleFunnel = "tailscale-funnel" // stable https://MACHINE.TAILNET.ts.net address
)

// Kinds lists every kind.
var Kinds = []string{CloudflareNamed, CloudflareQuick, TailscaleFunnel}

// Config is host.json's "front_door".
type Config struct {
	Kind    string `json:"kind"`
	Command string `json:"command,omitempty"` // cloudflared or tailscale binary; found on its own if empty

	// cloudflare-named: either a connector token (a tunnel made in Cloudflare's dashboard, with a
	// public hostname pointing at http://127.0.0.1:PORT), or a locally made tunnel's name or id
	// plus its credentials file. Hostname is the public name clients use.
	TokenFile       string `json:"token_file,omitempty"`
	Tunnel          string `json:"tunnel,omitempty"`
	CredentialsFile string `json:"credentials_file,omitempty"`
	Hostname        string `json:"hostname,omitempty"`

	// tailscale-funnel: the public HTTPS port (443, 8443 or 10000).
	HTTPSPort int `json:"https_port,omitempty"`

	// OnChange runs a command of the user's own whenever the address changes.
	Publish *Publish `json:"on_change,omitempty"`
}

// Publish says what to run whenever the address changes.
type Publish struct {
	// Command runs with APPLE_DEVICE_TUNNEL_PUBLIC_URL set to the new address.
	Command []string `json:"command,omitempty"`
}

// Validate checks the configuration.
func (c Config) Validate() error {
	switch c.Kind {
	case CloudflareNamed:
		if c.Hostname == "" {
			return errors.New("cloudflare-named needs hostname (the public name clients use)")
		}
		if (c.TokenFile == "") == (c.Tunnel == "") {
			return errors.New("cloudflare-named needs either token_file (dashboard tunnel) or tunnel + credentials_file")
		}
	case CloudflareQuick:
	case TailscaleFunnel:
		if c.HTTPSPort != 0 && c.HTTPSPort != 443 && c.HTTPSPort != 8443 && c.HTTPSPort != 10000 {
			return errors.New("tailscale-funnel https_port must be 443, 8443 or 10000")
		}
	default:
		return fmt.Errorf("unknown front door %q (have %s)", c.Kind, strings.Join(Kinds, ", "))
	}
	if p := c.Publish; p != nil && len(p.Command) == 0 {
		return errors.New("on_change needs a command")
	}
	return nil
}

// State is what the host knows about its front door, saved for `host status`.
type State struct {
	Kind      string    `json:"kind"`
	URL       string    `json:"url,omitempty"`
	Running   bool      `json:"running"`
	Error     string    `json:"error,omitempty"`
	Published string    `json:"published,omitempty"`
	Since     time.Time `json:"since"`
}

// Runner runs one front door.
type Runner struct {
	Config    Config
	Target    string // the host's local address, e.g. 127.0.0.1:7461
	Dir       string // the tunnel folder (state, empty cloudflared config)
	Log       *log.Logger
	OnURL     func(url string)
	mu        sync.Mutex
	state     State
	published string
}

// StatePath is where the state is saved.
func StatePath(dir string) string { return filepath.Join(dir, "front-door.json") }

// URLPath holds only the current public address and a newline (empty while there is none), for
// scripts of the user's own to read or watch.
func URLPath(dir string) string { return filepath.Join(dir, "public-url") }

func (r *Runner) setState(f func(*State)) {
	r.mu.Lock()
	f(&r.state)
	r.state.Kind = r.Config.Kind
	s := r.state
	r.mu.Unlock()
	b, _ := json.MarshalIndent(s, "", "  ")
	_ = os.WriteFile(StatePath(r.Dir), append(b, '\n'), 0o600)
}

// State returns the current state.
func (r *Runner) State() State {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.state
}

// lookPath finds the front door's program, also inside the macOS apps that ship it.
func lookPath(explicit string, names []string, appPaths []string) (string, error) {
	if explicit != "" {
		return explicit, nil
	}
	for _, n := range names {
		if p, err := exec.LookPath(n); err == nil {
			return p, nil
		}
	}
	for _, p := range appPaths {
		if st, err := os.Stat(p); err == nil && !st.IsDir() {
			return p, nil
		}
	}
	return "", fmt.Errorf("%s isn't installed", names[0])
}

var (
	quickURL = regexp.MustCompile(`https://[a-z0-9-]+\.trycloudflare\.com`)
	tsURL    = regexp.MustCompile(`https://[a-zA-Z0-9.-]+\.ts\.net(:[0-9]+)?`)
)

// command builds the program to run and how to read its address.
func (r *Runner) command() (path string, args, env []string, fixedURL string, pattern *regexp.Regexp, err error) {
	c := r.Config
	local := "http://" + r.Target
	switch c.Kind {
	case CloudflareNamed, CloudflareQuick:
		path, err = lookPath(c.Command, []string{"cloudflared"}, []string{"/usr/local/bin/cloudflared", "/opt/homebrew/bin/cloudflared"})
		if err != nil {
			return "", nil, nil, "", nil, fmt.Errorf("%w; install Cloudflare's cloudflared PKG from github.com/cloudflare/cloudflared/releases", err)
		}
		// An empty config file of our own, so ~/.cloudflared/config.yml never changes what runs.
		empty := filepath.Join(r.Dir, "cloudflared-empty.yml")
		_ = os.WriteFile(empty, []byte("{}\n"), 0o600)
		args = []string{"tunnel", "--no-autoupdate", "--config", empty}
		if c.Kind == CloudflareQuick {
			args = append(args, "--url", local)
			return path, args, nil, "", quickURL, nil
		}
		if c.TokenFile != "" {
			tok, err := os.ReadFile(c.TokenFile)
			if err != nil {
				return "", nil, nil, "", nil, fmt.Errorf("cloudflare token: %w", err)
			}
			args = append(args, "run")
			env = []string{"TUNNEL_TOKEN=" + strings.TrimSpace(string(tok))}
		} else {
			args = append(args, "--credentials-file", c.CredentialsFile, "run", "--url", local, c.Tunnel)
		}
		return path, args, env, "https://" + c.Hostname, nil, nil
	case TailscaleFunnel:
		path, err = lookPath(c.Command, []string{"tailscale"}, []string{"/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/usr/local/bin/tailscale"})
		if err != nil {
			return "", nil, nil, "", nil, fmt.Errorf("%w; install Tailscale and sign in", err)
		}
		port := c.HTTPSPort
		if port == 0 {
			port = 443
		}
		args = []string{"funnel", fmt.Sprintf("--https=%d", port), local}
		fixed := ""
		if name := tailscaleName(path); name != "" {
			fixed = "https://" + name
			if port != 443 {
				fixed += fmt.Sprintf(":%d", port)
			}
		}
		return path, args, nil, fixed, tsURL, nil
	}
	return "", nil, nil, "", nil, fmt.Errorf("unknown front door %q", c.Kind)
}

func tailscaleName(bin string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, bin, "status", "--json").Output()
	if err != nil {
		return ""
	}
	var st struct{ Self struct{ DNSName string } }
	if json.Unmarshal(out, &st) != nil {
		return ""
	}
	return strings.TrimSuffix(st.Self.DNSName, ".")
}

// Run keeps the front door up until ctx ends, restarting it when it exits.
func (r *Runner) Run(ctx context.Context) {
	backoff := 2 * time.Second
	for ctx.Err() == nil {
		started := time.Now()
		err := r.runOnce(ctx)
		if ctx.Err() != nil {
			break
		}
		r.setState(func(s *State) { s.Running = false; s.Error = fmt.Sprint(err) })
		r.Log.Printf("front door %s stopped: %v (restarting in %s)", r.Config.Kind, err, backoff)
		if time.Since(started) > 2*time.Minute {
			backoff = 2 * time.Second
		}
		select {
		case <-ctx.Done():
		case <-time.After(backoff):
		}
		if backoff < 2*time.Minute {
			backoff *= 2
		}
	}
	r.setState(func(s *State) { s.Running = false; s.Error = "" })
}

func (r *Runner) runOnce(ctx context.Context) error {
	path, args, env, fixed, pattern, err := r.command()
	if err != nil {
		return err
	}
	cmd := exec.CommandContext(ctx, path, args...)
	cmd.Env = append(os.Environ(), env...)
	cmd.WaitDelay = 5 * time.Second
	pr, pw := io.Pipe()
	cmd.Stdout, cmd.Stderr = pw, pw
	if err := cmd.Start(); err != nil {
		return err
	}
	r.Log.Printf("front door %s started: %s", r.Config.Kind, filepath.Base(path))
	r.setState(func(s *State) { s.Running = true; s.Error = ""; s.Since = time.Now(); s.URL = "" })
	_ = os.WriteFile(URLPath(r.Dir), nil, 0o644)
	if fixed != "" {
		r.found(fixed)
	}
	go func() {
		sc := bufio.NewScanner(pr)
		sc.Buffer(make([]byte, 64<<10), 1<<20)
		for sc.Scan() {
			line := sc.Text()
			r.Log.Printf("%s: %s", r.Config.Kind, line)
			if pattern != nil && r.State().URL == "" {
				if m := pattern.FindString(line); m != "" {
					r.found(m)
				}
			}
		}
	}()
	err = cmd.Wait()
	_ = pw.Close()
	return err
}

func (r *Runner) found(url string) {
	r.setState(func(s *State) { s.URL = url })
	_ = os.WriteFile(URLPath(r.Dir), []byte(url+"\n"), 0o644)
	r.Log.Printf("front door %s: clients use %s", r.Config.Kind, url)
	if r.OnURL != nil {
		r.OnURL(url)
	}
	if r.published == url || r.Config.Publish == nil {
		return
	}
	if err := r.publish(url); err != nil {
		r.Log.Printf("front door: publishing %s failed: %v", url, err)
		r.setState(func(s *State) { s.Error = "publish: " + err.Error() })
		return
	}
	r.published = url
	r.setState(func(s *State) { s.Published = url })
}

func (r *Runner) publish(url string) error {
	p := r.Config.Publish
	cmd := exec.Command(p.Command[0], p.Command[1:]...)
	cmd.Env = append(os.Environ(), "APPLE_DEVICE_TUNNEL_PUBLIC_URL="+url)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("on_change command: %v: %s", err, bytes.TrimSpace(out))
	}
	r.Log.Printf("front door: on_change command ran for %s", url)
	return nil
}

// LoadState reads the saved state.
func LoadState(dir string) (State, error) {
	var s State
	b, err := os.ReadFile(StatePath(dir))
	if err != nil {
		return s, err
	}
	return s, json.Unmarshal(b, &s)
}
