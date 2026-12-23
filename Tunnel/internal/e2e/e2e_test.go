// End-to-end tests: a real host (with a stand-in devicectl, usbmuxd and MCP server), real clients,
// a stand-in GitHub OIDC issuer, and the relay, all over real WebSockets on the loopback.
package e2e

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"crypto"

	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/auth"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/client"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/host"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/keys"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/relay"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/usbmux"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/wire"
)

// fakeUsbmuxd answers like usbmuxd for two devices; Connect turns the socket into an echo.
func fakeUsbmuxd(t *testing.T, path string) {
	ln, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	devs := []any{
		map[string]any{"DeviceID": 1, "MessageType": "Attached", "Properties": map[string]any{"SerialNumber": "UDID-1", "DeviceID": 1, "ConnectionType": "USB"}},
		map[string]any{"DeviceID": 2, "MessageType": "Attached", "Properties": map[string]any{"SerialNumber": "UDID-2", "DeviceID": 2, "ConnectionType": "USB"}},
	}
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				for {
					m, err := usbmux.Read(c)
					if err != nil {
						return
					}
					reply := usbmux.Message{Tag: m.Tag, Body: map[string]any{"MessageType": "Result", "Number": 0}}
					switch m.Body["MessageType"] {
					case "ListDevices":
						reply.Body = map[string]any{"DeviceList": devs}
					case "ReadPairRecord":
						reply.Body = map[string]any{"PairRecordData": []byte("pair-record-of-" + m.Body["PairRecordID"].(string))}
					case "Listen":
						_ = usbmux.Write(c, reply)
						for _, d := range devs {
							_ = usbmux.Write(c, usbmux.Message{Body: d.(map[string]any)})
						}
						_, _ = io.Copy(io.Discard, c)
						return
					case "Connect":
						_ = usbmux.Write(c, reply)
						_, _ = io.Copy(c, c)
						return
					}
					_ = usbmux.Write(c, reply)
				}
			}(c)
		}
	}()
}

func echoServer(t *testing.T) int {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() { defer c.Close(); _, _ = io.Copy(c, c) }()
		}
	}()
	return ln.Addr().(*net.TCPAddr).Port
}

// fakeIssuer signs GitHub-style tokens and serves them like the Actions runtime does.
type fakeIssuer struct {
	key    *rsa.PrivateKey
	srv    *httptest.Server
	claims map[string]any
}

func newIssuer(t *testing.T) *fakeIssuer {
	k, _ := rsa.GenerateKey(rand.Reader, 2048)
	fi := &fakeIssuer{key: k}
	mux := http.NewServeMux()
	mux.HandleFunc("/.well-known/jwks", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"keys": []any{map[string]any{
			"kty": "RSA", "kid": "k1", "alg": "RS256",
			"n": base64.RawURLEncoding.EncodeToString(k.N.Bytes()),
			"e": base64.RawURLEncoding.EncodeToString(big.NewInt(int64(k.E)).Bytes()),
		}}})
	})
	mux.HandleFunc("/token", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer runtime-token" {
			http.Error(w, "no", 401)
			return
		}
		c := map[string]any{}
		for k, v := range fi.claims {
			c[k] = v
		}
		c["iss"] = fi.srv.URL
		c["aud"] = r.URL.Query().Get("audience")
		c["exp"] = time.Now().Add(5 * time.Minute).Unix()
		c["iat"] = time.Now().Unix()
		_ = json.NewEncoder(w).Encode(map[string]string{"value": fi.sign(c)})
	})
	fi.srv = httptest.NewServer(mux)
	t.Cleanup(fi.srv.Close)
	return fi
}

func (fi *fakeIssuer) sign(claims map[string]any) string {
	h, _ := json.Marshal(map[string]string{"alg": "RS256", "kid": "k1", "typ": "JWT"})
	p, _ := json.Marshal(claims)
	in := base64.RawURLEncoding.EncodeToString(h) + "." + base64.RawURLEncoding.EncodeToString(p)
	sum := sha256.Sum256([]byte(in))
	sig, _ := rsa.SignPKCS1v15(rand.Reader, fi.key, crypto.SHA256, sum[:])
	return in + "." + base64.RawURLEncoding.EncodeToString(sig)
}

type env struct {
	dir      string
	hostKey  keys.Pair
	srv      *host.Server
	url      string
	echoPort int
	issuer   *fakeIssuer
	fullKey  string
	usbKey   string
}

func setup(t *testing.T) *env {
	dir := t.TempDir()
	t.Setenv("APPLE_DEVICE_MCP_DATA", dir)
	e := &env{dir: dir, echoPort: echoServer(t), issuer: newIssuer(t)}
	sock := filepath.Join(dir, "usbmuxd.sock")
	fakeUsbmuxd(t, sock)

	// devicectl stand-in: one iPhone whose "CoreDevice tunnel" is the loopback.
	devicectl := filepath.Join(dir, "devicectl")
	js := `{"result":{"devices":[{"identifier":"CD-1","deviceProperties":{"name":"Test iPhone","osVersionNumber":"27.2.1"},"hardwareProperties":{"udid":"UDID-1","platform":"iOS"},"connectionProperties":{"tunnelState":"connected","tunnelIPAddress":"127.0.0.1"}}]}}`
	script := "#!/bin/sh\nwhile [ $# -gt 1 ]; do shift; if [ \"$1\" = --json-output ]; then shift; printf '%s' '" + js + "' > \"$1\"; fi; done\n"
	if err := os.WriteFile(devicectl, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	p := host.DefaultPaths()
	k, _, err := keys.LoadOrCreate(p.Key())
	if err != nil {
		t.Fatal(err)
	}
	e.hostKey = k
	full, _ := keys.Generate()
	usb, _ := keys.Generate()
	e.fullKey = filepath.Join(dir, "full.key")
	e.usbKey = filepath.Join(dir, "usb.key")
	_ = keys.Save(e.fullKey, full)
	_ = keys.Save(e.usbKey, usb)

	cfg := host.DefaultConfig()
	cfg.Name = "Test Mac"
	cfg.MCPCommand = []string{"cat"}
	cfg.MCPDeviceFilter = false
	cfg.UsbmuxdSocket = sock
	cfg.Devicectl = []string{devicectl}
	cfg.Devices = []host.StaticDevice{{Name: "Living Room", Addresses: []string{"127.0.0.1"}}}
	cfg.GitHubIssuer = e.issuer.srv.URL
	cfg.GitHubJWKS = e.issuer.srv.URL + "/.well-known/jwks"
	cfg.Clients = []host.Client{
		{Name: "sandbox", Key: keys.EncodePublic(full.Public), Services: host.AllServices, Devices: []string{"*"}},
		{Name: "usb-only", Key: keys.EncodePublic(usb.Public), Services: []string{"usbmux", "tcp", "mcp", "devices"}, Devices: []string{"UDID-1"}, Ports: []int{e.echoPort}},
		{Name: "actions", GitHub: &auth.GitHubRule{Repository: "0rg4n1z4t10n/apple-device-mcp", Refs: []string{"refs/heads/master", "refs/heads/claude/**"}}, Services: []string{"mcp", "devices"}, Devices: []string{"*"}},
	}
	if err := host.SaveConfig(p.Config(), cfg); err != nil {
		t.Fatal(err)
	}
	srv, err := host.NewServer(p, log.New(io.Discard, "", 0))
	if err != nil {
		t.Fatal(err)
	}
	if testing.Verbose() {
		srv.Log = log.New(os.Stderr, "host ", 0)
	}
	e.srv = srv
	hs := httptest.NewServer(srv.Handler())
	t.Cleanup(hs.Close)
	e.url = "ws" + strings.TrimPrefix(hs.URL, "http") + "/v1/tunnel"
	return e
}

func (e *env) client(keyFile string) *client.Client {
	return client.New(client.Options{URL: e.url, HostKey: e.hostKey.Public, KeyFile: keyFile, Name: "test"})
}

func TestDevicesAndMCP(t *testing.T) {
	e := setup(t)
	ctx := context.Background()
	c := e.client(e.fullKey)
	defer c.Close()
	raw, err := c.Devices(ctx)
	if err != nil {
		t.Fatal(err)
	}
	var devs []host.Device
	_ = json.Unmarshal(raw, &devs)
	names := map[string]bool{}
	for _, d := range devs {
		names[d.Name+"/"+d.UDID] = true
	}
	if !names["Test iPhone/UDID-1"] || !names["Living Room/"] {
		t.Fatalf("devices = %s", raw)
	}
	if c.Welcome.Host != "Test Mac" || c.Welcome.Name != "sandbox" {
		t.Fatalf("welcome = %+v", c.Welcome)
	}

	// MCP: the host's command is `cat`, so a JSON-RPC line comes straight back.
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	go func() { _ = c.Stdio(ctx, inR, outW); outW.Close() }()
	line := `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`
	go func() { _, _ = inW.Write([]byte(line + "\n")) }()
	got, err := bufio.NewReader(outR).ReadString('\n')
	if err != nil || strings.TrimSpace(got) != line {
		t.Fatalf("mcp echo = %q, %v", got, err)
	}
	inW.Close()
}

func TestTCPForward(t *testing.T) {
	e := setup(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	for _, dev := range []string{"Test iPhone", "CD-1", "UDID-1", "Living Room"} {
		c := e.client(e.fullKey)
		addrCh := make(chan net.Addr, 1)
		go func() {
			_ = c.Listen(ctx, "127.0.0.1:0", wire.Request{Service: "tcp", Device: dev, Port: e.echoPort}, func(a net.Addr) { addrCh <- a })
		}()
		conn, err := net.Dial("tcp", (<-addrCh).String())
		if err != nil {
			t.Fatal(err)
		}
		msg := "hello " + dev + "\n"
		_, _ = conn.Write([]byte(msg))
		got, err := bufio.NewReader(conn).ReadString('\n')
		if got != msg {
			t.Fatalf("%s: echo = %q, %v", dev, got, err)
		}
		conn.Close()
		c.Close()
	}
}

func TestRestrictedClient(t *testing.T) {
	e := setup(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	c := e.client(e.usbKey)
	defer c.Close()

	// Only its device in the list.
	raw, err := c.Devices(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), "Living Room") || !strings.Contains(string(raw), "UDID-1") {
		t.Fatalf("restricted devices = %s", raw)
	}
	// MCP can't be limited to one device yet, so it is refused.
	if _, _, err := c.Open(ctx, wire.Request{Service: "mcp"}); err == nil || !strings.Contains(err.Error(), "mcp_device_filter") {
		t.Fatalf("mcp for a restricted client: %v", err)
	}
	// TCP to another device, or another port, is refused.
	if _, _, err := c.Open(ctx, wire.Request{Service: "tcp", Device: "Living Room", Port: e.echoPort}); err == nil {
		t.Fatal("tcp to an unshared device was allowed")
	}
	if _, _, err := c.Open(ctx, wire.Request{Service: "tcp", Device: "UDID-1", Port: 1}); err == nil {
		t.Fatal("tcp to an unlisted port was allowed")
	}

	// usbmux through a local socket, as libimobiledevice would use it.
	sock := filepath.Join(e.dir, "client-usbmuxd.sock")
	ready := make(chan struct{})
	go func() {
		_ = c.Listen(ctx, "unix:"+sock, wire.Request{Service: "usbmux"}, func(net.Addr) { close(ready) })
	}()
	<-ready
	call := func(body map[string]any) map[string]any {
		conn, err := net.Dial("unix", sock)
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		if err := usbmux.Write(conn, usbmux.Message{Tag: 7, Body: body}); err != nil {
			t.Fatal(err)
		}
		m, err := usbmux.Read(conn)
		if err != nil {
			t.Fatal(err)
		}
		return m.Body
	}
	list := call(map[string]any{"MessageType": "ListDevices"})["DeviceList"].([]any)
	if len(list) != 1 {
		t.Fatalf("usbmux list = %v", list)
	}
	if pr := call(map[string]any{"MessageType": "ReadPairRecord", "PairRecordID": "UDID-1"}); string(pr["PairRecordData"].([]byte)) != "pair-record-of-UDID-1" {
		t.Fatalf("pair record = %v", pr)
	}
	if pr := call(map[string]any{"MessageType": "ReadPairRecord", "PairRecordID": "UDID-2"}); pr["Number"] == nil {
		t.Fatalf("pair record of an unshared device was read: %v", pr)
	}
	if r := call(map[string]any{"MessageType": "SavePairRecord", "PairRecordID": "UDID-1"}); r["Number"] == nil || r["Number"].(uint64) == 0 {
		t.Fatalf("SavePairRecord was allowed: %v", r)
	}
	if r := call(map[string]any{"MessageType": "Connect", "DeviceID": 2, "PortNumber": 32498}); r["Number"].(uint64) != usbmux.ResultBadDevice {
		t.Fatalf("Connect to an unshared device: %v", r)
	}

	// Connect to the shared device, then the socket is the device's port (here an echo).
	conn, _ := net.Dial("unix", sock)
	defer conn.Close()
	_ = usbmux.Write(conn, usbmux.Message{Tag: 8, Body: map[string]any{"MessageType": "Connect", "DeviceID": 1, "PortNumber": 32498}})
	if m, err := usbmux.Read(conn); err != nil || m.Body["Number"].(uint64) != 0 {
		t.Fatalf("connect: %v %v", m.Body, err)
	}
	_, _ = conn.Write([]byte("lockdown?\n"))
	if got, _ := bufio.NewReader(conn).ReadString('\n'); got != "lockdown?\n" {
		t.Fatalf("device stream = %q", got)
	}

	// Listen events only show the shared device.
	lc, _ := net.Dial("unix", sock)
	defer lc.Close()
	_ = usbmux.Write(lc, usbmux.Message{Tag: 9, Body: map[string]any{"MessageType": "Listen"}})
	if m, _ := usbmux.Read(lc); m.Body["Number"].(uint64) != 0 {
		t.Fatal("listen failed")
	}
	ev, err := usbmux.Read(lc)
	if err != nil || ev.Body["DeviceID"].(uint64) != 1 {
		t.Fatalf("first event = %v %v", ev.Body, err)
	}
	_ = lc.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
	if ev, err := usbmux.Read(lc); err == nil {
		t.Fatalf("unshared device event leaked: %v", ev.Body)
	}
}

func TestRefusals(t *testing.T) {
	e := setup(t)
	ctx := context.Background()
	stranger, _ := keys.Generate()
	sf := filepath.Join(e.dir, "stranger.key")
	_ = keys.Save(sf, stranger)
	if _, err := e.client(sf).Devices(ctx); err == nil || !strings.Contains(err.Error(), "not allowed") {
		t.Fatalf("unknown key: %v", err)
	}
	// A client that pinned another host key can't complete the handshake.
	other, _ := keys.Generate()
	c := client.New(client.Options{URL: e.url, HostKey: other.Public, KeyFile: e.fullKey})
	if _, err := c.Devices(ctx); err == nil {
		t.Fatal("handshake with the wrong host key succeeded")
	}
	// Revoking takes effect for new sessions without a restart.
	p := host.DefaultPaths()
	cfg, _ := host.LoadConfig(p.Config())
	cfg.Clients[0].Disabled = true
	_ = host.SaveConfig(p.Config(), cfg)
	if _, err := e.client(e.fullKey).Devices(ctx); err == nil {
		t.Fatal("disabled client got in")
	}
}

func TestGitHubOIDC(t *testing.T) {
	e := setup(t)
	ctx := context.Background()
	t.Setenv("ACTIONS_ID_TOKEN_REQUEST_URL", e.issuer.srv.URL+"/token?api-version=2.0")
	t.Setenv("ACTIONS_ID_TOKEN_REQUEST_TOKEN", "runtime-token")
	gh := func() *client.Client {
		return client.New(client.Options{URL: e.url, HostKey: e.hostKey.Public, GitHub: true})
	}
	cases := []struct {
		claims map[string]any
		ok     bool
	}{
		{map[string]any{"repository": "0rg4n1z4t10n/apple-device-mcp", "ref": "refs/heads/master", "event_name": "push", "run_id": "1"}, true},
		{map[string]any{"repository": "0rg4n1z4t10n/apple-device-mcp", "ref": "refs/heads/claude/x-1", "event_name": "workflow_dispatch", "run_id": "2"}, true},
		{map[string]any{"repository": "someone/fork", "ref": "refs/heads/master", "event_name": "push"}, false},
		{map[string]any{"repository": "0rg4n1z4t10n/apple-device-mcp", "ref": "refs/heads/feature", "event_name": "push"}, false},
		{map[string]any{"repository": "0rg4n1z4t10n/apple-device-mcp", "ref": "refs/heads/master", "event_name": "pull_request_target"}, false},
	}
	for i, tc := range cases {
		e.issuer.claims = tc.claims
		c := gh()
		_, err := c.Devices(ctx)
		if (err == nil) != tc.ok {
			t.Errorf("case %d (%v): err = %v", i, tc.claims, err)
		}
		c.Close()
	}
	// A token minted for another host's audience is refused.
	e.issuer.claims = cases[0].claims
	tok := e.issuer.sign(map[string]any{"iss": e.issuer.srv.URL, "aud": "apple-device-tunnel:0000", "exp": time.Now().Add(time.Minute).Unix(), "repository": "0rg4n1z4t10n/apple-device-mcp", "ref": "refs/heads/master"})
	v := &auth.Verifier{Issuer: e.issuer.srv.URL, JWKSURL: e.issuer.srv.URL + "/.well-known/jwks"}
	if _, err := v.Verify(tok, keys.Audience(e.hostKey.Public)); err == nil {
		t.Fatal("wrong audience accepted")
	}
}

func TestRelay(t *testing.T) {
	e := setup(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	r := &relay.Relay{HostToken: "secret", Log: log.New(io.Discard, "", 0)}
	rs := httptest.NewServer(r.Handler())
	defer rs.Close()
	base := "ws" + strings.TrimPrefix(rs.URL, "http")
	go e.srv.ServeRelay(ctx, base, "secret")
	url := base + "/v1/connect/" + keys.Fingerprint(e.hostKey.Public)
	var err error
	for i := 0; i < 50; i++ {
		c := client.New(client.Options{URL: url, HostKey: e.hostKey.Public, KeyFile: e.fullKey})
		var raw json.RawMessage
		raw, err = c.Devices(ctx)
		c.Close()
		if err == nil {
			if !strings.Contains(string(raw), "Test iPhone") {
				t.Fatalf("devices via relay = %s", raw)
			}
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if err != nil {
		t.Fatalf("via relay: %v", err)
	}
	// A host without the relay token can't register.
	resp, _ := http.Get(rs.URL + "/v1/host/x")
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("relay without token: %d", resp.StatusCode)
	}
	_ = strconv.Itoa
	_ = fmt.Sprint
}

// TestThroughTLSFrontDoor reaches the host the way Cloudflare and Tailscale Funnel carry it: an
// HTTPS reverse proxy that terminates TLS and forwards the WebSocket to the loopback listener.
func TestThroughTLSFrontDoor(t *testing.T) {
	e := setup(t)
	target, _ := url.Parse("http" + strings.TrimSuffix(strings.TrimPrefix(e.url, "ws"), "/v1/tunnel"))
	proxy := httptest.NewTLSServer(httputil.NewSingleHostReverseProxy(target))
	defer proxy.Close()
	c := client.New(client.Options{URL: proxy.URL, HostKey: e.hostKey.Public, KeyFile: e.fullKey, HTTPClient: proxy.Client()})
	defer c.Close()
	raw, err := c.Devices(context.Background())
	if err != nil || !strings.Contains(string(raw), "Test iPhone") {
		t.Fatalf("through front door: %s %v", raw, err)
	}
}

// TestRestrictedMCP: with the MCP server's device filter on, a client limited to some devices
// gets an MCP server started with exactly that list.
func TestRestrictedMCP(t *testing.T) {
	e := setup(t)
	p := host.DefaultPaths()
	cfg, _ := host.LoadConfig(p.Config())
	cfg.MCPDeviceFilter = true
	cfg.MCPCommand = []string{"sh", "-c", `echo "$APPLE_DEVICE_MCP_ALLOWED_DEVICES|$APPLE_DEVICE_MCP_DEVICE"`}
	_ = host.SaveConfig(p.Config(), cfg)
	c := e.client(e.usbKey)
	defer c.Close()
	var out strings.Builder
	if err := c.Stdio(context.Background(), strings.NewReader(""), &out); err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(out.String()) != "UDID-1|UDID-1" {
		t.Fatalf("mcp env = %q", out.String())
	}
}
