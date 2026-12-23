// Package client is the remote side of the tunnel: a Claude sandbox, a GitHub Actions runner, or
// any Linux or macOS machine.
package client

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/hashicorp/yamux"

	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/keys"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/wire"
)

// Options say where the host is and how to prove who we are.
type Options struct {
	URL     string        // https://front-door, wss://.../v1/tunnel, a relay's wss://.../v1/connect/{hostID}, or github-variable:owner/repo/NAME
	HostKey []byte        // pinned host public key
	KeyFile string        // client key (key auth); empty for GitHub OIDC
	GitHub  bool          // use the Actions job's OIDC token
	Name    string        // a label for the host's log
	Wait    time.Duration // how long to keep retrying the first connection (default 30s)
	// HTTPClient dials the WebSocket; nil uses http.DefaultClient (which honors HTTPS_PROXY).
	HTTPClient *http.Client
}

// FromEnv fills unset options from APPLE_DEVICE_TUNNEL_* variables.
func (o *Options) FromEnv() error {
	if o.URL == "" {
		o.URL = os.Getenv("APPLE_DEVICE_TUNNEL_URL")
	}
	if o.HostKey == nil {
		if s := os.Getenv("APPLE_DEVICE_TUNNEL_HOST_KEY"); s != "" {
			k, err := keys.ParsePublic(s)
			if err != nil {
				return fmt.Errorf("APPLE_DEVICE_TUNNEL_HOST_KEY: %w", err)
			}
			o.HostKey = k
		}
	}
	if o.KeyFile == "" {
		o.KeyFile = os.Getenv("APPLE_DEVICE_TUNNEL_KEY_FILE")
	}
	if o.KeyFile == "" && !o.GitHub && os.Getenv("ACTIONS_ID_TOKEN_REQUEST_URL") != "" {
		o.GitHub = true
	}
	if o.URL == "" {
		return errors.New("no host address: set --url or APPLE_DEVICE_TUNNEL_URL")
	}
	if o.HostKey == nil {
		return errors.New("no host key: set --host-key or APPLE_DEVICE_TUNNEL_HOST_KEY (from `apple-device-tunnel host init` on the Mac)")
	}
	if o.KeyFile == "" && !o.GitHub {
		return errors.New("no credentials: set --key-file (a key the host allows) or run in a GitHub Actions job with `permissions: id-token: write`")
	}
	return nil
}

// NormalizeURL accepts what front doors print (https://x.trycloudflare.com, https://mac.tailnet.ts.net)
// as well as full wss:// addresses, and adds the tunnel path when it's missing.
func NormalizeURL(s string) (string, error) {
	s = strings.TrimSpace(s)
	u, err := url.Parse(s)
	if err != nil || u.Host == "" {
		return "", fmt.Errorf("bad host address %q", s)
	}
	switch u.Scheme {
	case "https":
		u.Scheme = "wss"
	case "http":
		u.Scheme = "ws"
	case "wss", "ws":
	default:
		return "", fmt.Errorf("host address %q must be https://, wss://, http:// or ws://", s)
	}
	if u.Path == "" || u.Path == "/" {
		u.Path = "/v1/tunnel"
	}
	return u.String(), nil
}

// ResolveURL turns "github-variable:owner/repo/NAME" into the variable's value (read with
// GITHUB_TOKEN or GH_TOKEN, or the gh command line), so a client follows a quick tunnel's changing
// address. Anything else is returned as is.
func ResolveURL(ctx context.Context, s string) (string, error) {
	ref, ok := strings.CutPrefix(s, "github-variable:")
	if !ok {
		return s, nil
	}
	parts := strings.Split(ref, "/")
	if len(parts) != 3 {
		return "", fmt.Errorf("github-variable: needs owner/repo/NAME")
	}
	path := fmt.Sprintf("repos/%s/%s/actions/variables/%s", parts[0], parts[1], parts[2])
	tok := os.Getenv("GITHUB_TOKEN")
	if tok == "" {
		tok = os.Getenv("GH_TOKEN")
	}
	var body []byte
	if tok != "" {
		api := os.Getenv("GITHUB_API_URL")
		if api == "" {
			api = "https://api.github.com"
		}
		req, _ := http.NewRequestWithContext(ctx, "GET", api+"/"+path, nil)
		req.Header.Set("Authorization", "Bearer "+tok)
		req.Header.Set("Accept", "application/vnd.github+json")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			return "", err
		}
		defer resp.Body.Close()
		body, _ = io.ReadAll(io.LimitReader(resp.Body, 64<<10))
		if resp.StatusCode != 200 {
			return "", fmt.Errorf("reading %s: HTTP %d", ref, resp.StatusCode)
		}
	} else {
		out, err := exec.CommandContext(ctx, "gh", "api", path).Output()
		if err != nil {
			return "", fmt.Errorf("reading %s needs GITHUB_TOKEN or the gh command line: %w", ref, err)
		}
		body = out
	}
	var v struct{ Value string }
	if err := json.Unmarshal(body, &v); err != nil || v.Value == "" {
		return "", fmt.Errorf("variable %s has no value", ref)
	}
	return v.Value, nil
}

// GitHubToken asks the Actions runtime for an OIDC token with the given audience.
func GitHubToken(ctx context.Context, audience string) (string, error) {
	reqURL, reqTok := os.Getenv("ACTIONS_ID_TOKEN_REQUEST_URL"), os.Getenv("ACTIONS_ID_TOKEN_REQUEST_TOKEN")
	if reqURL == "" || reqTok == "" {
		return "", errors.New("no GitHub OIDC token here: the job needs `permissions: id-token: write`")
	}
	u, err := url.Parse(reqURL)
	if err != nil {
		return "", err
	}
	q := u.Query()
	q.Set("audience", audience)
	u.RawQuery = q.Encode()
	req, _ := http.NewRequestWithContext(ctx, "GET", u.String(), nil)
	req.Header.Set("Authorization", "Bearer "+reqTok)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return "", fmt.Errorf("GitHub OIDC token request: HTTP %d %s", resp.StatusCode, b)
	}
	var out struct{ Value string }
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return "", err
	}
	return out.Value, nil
}

// Client holds one session and reconnects when it drops.
type Client struct {
	opts    Options
	mu      sync.Mutex
	sess    *yamux.Session
	Welcome wire.Welcome
}

// New makes a client; nothing connects until first use.
func New(o Options) *Client { return &Client{opts: o} }

func (c *Client) session(ctx context.Context) (*yamux.Session, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.sess != nil && !c.sess.IsClosed() {
		return c.sess, nil
	}
	var static keys.Pair
	hello := wire.Hello{Client: c.opts.Name}
	if c.opts.KeyFile != "" {
		k, err := keys.Load(c.opts.KeyFile)
		if err != nil {
			return nil, err
		}
		static, hello.Auth = k, "key"
	} else {
		k, err := keys.Generate()
		if err != nil {
			return nil, err
		}
		tok, err := GitHubToken(ctx, keys.Audience(c.opts.HostKey))
		if err != nil {
			return nil, err
		}
		static, hello.Auth, hello.Token = k, "github", tok
	}
	raw0, err := ResolveURL(ctx, c.opts.URL)
	if err != nil {
		return nil, err
	}
	target, err := NormalizeURL(raw0)
	if err != nil {
		return nil, err
	}
	// A fresh quick tunnel can take a few seconds to resolve; keep trying for Wait.
	wait := c.opts.Wait
	if wait == 0 {
		wait = 30 * time.Second
	}
	deadline := time.Now().Add(wait)
	var ws *websocket.Conn
	for {
		dctx, cancel := context.WithTimeout(ctx, 30*time.Second)
		ws, _, err = websocket.Dial(dctx, target, &websocket.DialOptions{HTTPClient: c.opts.HTTPClient})
		cancel()
		if err == nil || ctx.Err() != nil || time.Now().After(deadline) {
			break
		}
		time.Sleep(2 * time.Second)
	}
	if err != nil {
		return nil, fmt.Errorf("could not reach the host at %s: %w", target, err)
	}
	ws.SetReadLimit(1 << 20)
	raw := websocket.NetConn(context.Background(), ws, websocket.MessageBinary)
	sess, w, err := wire.Dial(raw, static, c.opts.HostKey, hello)
	if err != nil {
		_ = raw.Close()
		return nil, err
	}
	c.sess, c.Welcome = sess, w
	return sess, nil
}

// Open opens a service stream and checks the host's answer.
func (c *Client) Open(ctx context.Context, req wire.Request) (net.Conn, wire.Response, error) {
	sess, err := c.session(ctx)
	if err != nil {
		return nil, wire.Response{}, err
	}
	st, err := sess.OpenStream()
	if err != nil {
		return nil, wire.Response{}, err
	}
	if err := wire.WriteJSONLine(st, req); err != nil {
		_ = st.Close()
		return nil, wire.Response{}, err
	}
	_ = st.SetReadDeadline(time.Now().Add(60 * time.Second))
	var resp wire.Response
	if err := wire.ReadJSONLine(st, &resp); err != nil {
		_ = st.Close()
		return nil, resp, fmt.Errorf("the host closed the %s stream: %w", req.Service, err)
	}
	_ = st.SetReadDeadline(time.Time{})
	if !resp.OK {
		_ = st.Close()
		return nil, resp, errors.New(resp.Error)
	}
	return st, resp, nil
}

// Devices lists the devices this client may use.
func (c *Client) Devices(ctx context.Context) (json.RawMessage, error) {
	st, resp, err := c.Open(ctx, wire.Request{Service: "devices"})
	if err != nil {
		return nil, err
	}
	_ = st.Close()
	return resp.Devices, nil
}

// Stdio bridges in/out to a remote MCP server (for `claude mcp add ... -- apple-device-tunnel mcp`).
func (c *Client) Stdio(ctx context.Context, in io.Reader, out io.Writer) error {
	st, _, err := c.Open(ctx, wire.Request{Service: "mcp"})
	if err != nil {
		return err
	}
	defer st.Close()
	go func() {
		_, _ = io.Copy(st, in)
		_ = st.Close()
	}()
	_, err = io.Copy(out, st)
	return err
}

// Listen accepts local connections on addr ("unix:/path" or "host:port") and serves each with a
// new stream for req.
func (c *Client) Listen(ctx context.Context, addr string, req wire.Request, ready func(net.Addr)) error {
	network, a := "tcp", addr
	if p, ok := strings.CutPrefix(addr, "unix:"); ok {
		network, a = "unix", p
		_ = os.Remove(a)
	}
	ln, err := net.Listen(network, a)
	if err != nil {
		return err
	}
	if network == "unix" {
		_ = os.Chmod(a, 0o600)
	}
	go func() { <-ctx.Done(); _ = ln.Close() }()
	if ready != nil {
		ready(ln.Addr())
	}
	for {
		lc, err := ln.Accept()
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			return err
		}
		go func() {
			st, _, err := c.Open(ctx, req)
			if err != nil {
				fmt.Fprintf(os.Stderr, "apple-device-tunnel: %s: %v\n", req.Service, err)
				_ = lc.Close()
				return
			}
			wire.Pipe(lc, st)
		}()
	}
}

// Close ends the session.
func (c *Client) Close() {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.sess != nil {
		_ = c.sess.Close()
	}
}
