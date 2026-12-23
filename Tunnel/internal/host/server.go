package host

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/hashicorp/yamux"

	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/auth"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/keys"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/usbmux"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/wire"
)

// Server is a running host.
type Server struct {
	Paths Paths
	Key   keys.Pair
	Log   *log.Logger

	inv      Inventory
	verifier *auth.Verifier
	vmu      sync.Mutex
}

// NewServer loads the host key (made by `host init`).
func NewServer(p Paths, logger *log.Logger) (*Server, error) {
	k, err := keys.Load(p.Key())
	if err != nil {
		return nil, fmt.Errorf("host key: %w (run `apple-device-tunnel host init`)", err)
	}
	return &Server{Paths: p, Key: k, Log: logger}, nil
}

func (s *Server) config() (Config, error) { return LoadConfig(s.Paths.Config()) }

func (s *Server) githubVerifier(c Config) *auth.Verifier {
	s.vmu.Lock()
	defer s.vmu.Unlock()
	issuer, jwks := auth.GitHubIssuer, auth.GitHubIssuer+"/.well-known/jwks"
	if c.GitHubIssuer != "" {
		issuer = c.GitHubIssuer
	}
	if c.GitHubJWKS != "" {
		jwks = c.GitHubJWKS
	}
	if s.verifier == nil || s.verifier.Issuer != issuer || s.verifier.JWKSURL != jwks {
		s.verifier = &auth.Verifier{Issuer: issuer, JWKSURL: jwks}
	}
	return s.verifier
}

// grant is what an authorized client may do in this session.
type grant struct {
	client Client
	label  string
}

// authorize matches a handshake against host.json (read fresh, so edits apply to new sessions).
func (s *Server) authorize(static []byte, hello wire.Hello) (grant, error) {
	c, err := s.config()
	if err != nil {
		return grant{}, errors.New("host configuration error")
	}
	switch hello.Auth {
	case "key":
		for _, cl := range c.Clients {
			if cl.Disabled || cl.Key == "" {
				continue
			}
			pub, _ := keys.ParsePublic(cl.Key)
			if subtle.ConstantTimeCompare(pub, static) == 1 {
				return grant{client: cl, label: cl.Name}, nil
			}
		}
		return grant{}, fmt.Errorf("this client key (%s) is not allowed on this host", keys.Fingerprint(static))
	case "github":
		claims, err := s.githubVerifier(c).Verify(hello.Token, keys.Audience(s.Key.Public))
		if err != nil {
			return grant{}, fmt.Errorf("GitHub token refused: %v", err)
		}
		var why []string
		for _, cl := range c.Clients {
			if cl.Disabled || cl.GitHub == nil {
				continue
			}
			if err := cl.GitHub.Match(claims); err != nil {
				why = append(why, cl.Name+": "+err.Error())
				continue
			}
			return grant{client: cl, label: fmt.Sprintf("%s (%s run %s, %s)", cl.Name, claims.Repository, claims.RunID, claims.Ref)}, nil
		}
		if len(why) == 0 {
			return grant{}, errors.New("no GitHub rule on this host")
		}
		return grant{}, errors.New("no GitHub rule matches: " + strings.Join(why, "; "))
	}
	return grant{}, fmt.Errorf("unknown auth method %q", hello.Auth)
}

// ServeConn runs one session on a raw byte stream (a WebSocket, a relay pipe).
func (s *Server) ServeConn(raw net.Conn) {
	defer raw.Close()
	var g grant
	sess, _, _, err := wire.Accept(raw, s.Key, s.hostName(), func(static []byte, hello wire.Hello) (string, []string, error) {
		var err error
		g, err = s.authorize(static, hello)
		if err != nil {
			return "", nil, err
		}
		return g.client.Name, g.client.Services, nil
	})
	if err != nil {
		s.Log.Printf("session from %s refused: %v", raw.RemoteAddr(), err)
		return
	}
	s.Log.Printf("session open: %s", g.label)
	defer s.Log.Printf("session closed: %s", g.label)
	defer sess.Close()
	for {
		st, err := sess.AcceptStream()
		if err != nil {
			return
		}
		go s.serveStream(st, g)
	}
}

func (s *Server) hostName() string {
	if c, err := s.config(); err == nil && c.Name != "" {
		return c.Name
	}
	return "apple-device-tunnel host"
}

func (s *Server) allowedDevice(g grant, d Device) bool {
	for _, q := range g.client.Devices {
		if d.matches(q) {
			return true
		}
	}
	return false
}

func fail(st io.WriteCloser, format string, args ...any) {
	_ = wire.WriteJSONLine(st, wire.Response{OK: false, Error: fmt.Sprintf(format, args...)})
	_ = st.Close()
}

func (s *Server) serveStream(st *yamux.Stream, g grant) {
	_ = st.SetReadDeadline(time.Now().Add(30 * time.Second))
	var req wire.Request
	if err := wire.ReadJSONLine(st, &req); err != nil {
		_ = st.Close()
		return
	}
	_ = st.SetReadDeadline(time.Time{})
	if !contains(g.client.Services, req.Service) {
		fail(st, "service %q is not allowed for %s", req.Service, g.client.Name)
		return
	}
	c, err := s.config()
	if err != nil {
		fail(st, "host configuration error")
		return
	}
	switch req.Service {
	case SvcDevices:
		var list []Device
		for _, d := range s.inv.List(c) {
			if s.allowedDevice(g, d) {
				list = append(list, d)
			}
		}
		if list == nil {
			list = []Device{}
		}
		b, _ := json.Marshal(list)
		_ = wire.WriteJSONLine(st, wire.Response{OK: true, Devices: b})
		_ = st.Close()
	case SvcMCP:
		s.serveMCP(st, g, c)
	case SvcUsbmux:
		s.serveUsbmux(st, g, c)
	case SvcTCP:
		s.serveTCP(st, g, c, req)
	default:
		fail(st, "unknown service %q", req.Service)
	}
}

func (s *Server) serveMCP(st *yamux.Stream, g grant, c Config) {
	if len(c.MCPCommand) == 0 {
		fail(st, "the host has no mcp_command")
		return
	}
	cmd := exec.Command(c.MCPCommand[0], c.MCPCommand[1:]...)
	if !contains(g.client.Devices, "*") {
		// Every MCP tool takes a device argument, so a client limited to some devices may only
		// use an MCP server that enforces the same list.
		if !c.MCPDeviceFilter {
			fail(st, "%s may only use some devices, and this host's MCP server can't be limited to them; give it devices [\"*\"] or turn on mcp_device_filter once the server supports APPLE_DEVICE_MCP_ALLOWED_DEVICES", g.client.Name)
			return
		}
		cmd.Env = append(cmd.Environ(), "APPLE_DEVICE_MCP_ALLOWED_DEVICES="+strings.Join(g.client.Devices, "\n"))
		if len(g.client.Devices) == 1 {
			cmd.Env = append(cmd.Env, "APPLE_DEVICE_MCP_DEVICE="+g.client.Devices[0])
		}
	}
	stdin, _ := cmd.StdinPipe()
	stdout, _ := cmd.StdoutPipe()
	cmd.Stderr = logWriter{s.Log, "mcp[" + g.client.Name + "] "}
	if err := cmd.Start(); err != nil {
		fail(st, "could not start the MCP server: %v", err)
		return
	}
	_ = wire.WriteJSONLine(st, wire.Response{OK: true})
	s.Log.Printf("%s: MCP server started (pid %d)", g.label, cmd.Process.Pid)
	go func() { _, _ = io.Copy(stdin, st); _ = stdin.Close() }()
	_, _ = io.Copy(st, stdout)
	_ = st.Close()
	done := make(chan struct{})
	go func() { _ = cmd.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		_ = cmd.Process.Kill()
		<-done
	}
}

func (s *Server) serveUsbmux(st *yamux.Stream, g grant, c Config) {
	devs := s.inv.List(c)
	allow := func(serial string) bool {
		if serial == "" {
			return false
		}
		for _, d := range devs {
			if strings.EqualFold(d.UDID, serial) {
				return s.allowedDevice(g, d)
			}
		}
		return s.allowedDevice(g, Device{UDID: serial})
	}
	_ = wire.WriteJSONLine(st, wire.Response{OK: true})
	err := usbmux.Proxy(st, func() (net.Conn, error) {
		return net.DialTimeout("unix", c.UsbmuxdSocket, 5*time.Second)
	}, usbmux.Policy{AllowSerial: allow, AllowPairRead: true})
	if err != nil {
		s.Log.Printf("%s: usbmux: %v", g.label, err)
	}
}

func (s *Server) serveTCP(st *yamux.Stream, g grant, c Config, req wire.Request) {
	if req.Port <= 0 || req.Port > 65535 {
		fail(st, "tcp needs a port")
		return
	}
	if len(g.client.Ports) > 0 {
		ok := false
		for _, p := range g.client.Ports {
			ok = ok || p == req.Port
		}
		if !ok {
			fail(st, "port %d is not allowed for %s", req.Port, g.client.Name)
			return
		}
	}
	var dev *Device
	for _, d := range s.inv.List(c) {
		if d.matches(req.Device) && req.Device != "*" {
			d := d
			dev = &d
			break
		}
	}
	if dev == nil || !s.allowedDevice(g, *dev) {
		fail(st, "device %q is not shared with %s", req.Device, g.client.Name)
		return
	}
	var targets []string
	if (req.Via == "" || req.Via == "tunnel") && dev.TunnelIP != "" {
		targets = append(targets, dev.TunnelIP)
	}
	if req.Via == "" || req.Via == "lan" {
		targets = append(targets, dev.Addresses...)
	}
	if len(targets) == 0 {
		fail(st, "device %q has no reachable address (no CoreDevice tunnel up and no addresses in host.json)", dev.Name)
		return
	}
	var conn net.Conn
	var lastErr error
	for _, t := range targets {
		conn, lastErr = net.DialTimeout("tcp", net.JoinHostPort(t, strconv.Itoa(req.Port)), 10*time.Second)
		if lastErr == nil {
			break
		}
	}
	if conn == nil {
		fail(st, "could not reach %s port %d: %v", dev.Name, req.Port, lastErr)
		return
	}
	_ = wire.WriteJSONLine(st, wire.Response{OK: true})
	wire.Pipe(st, conn)
}

type logWriter struct {
	l      *log.Logger
	prefix string
}

func (w logWriter) Write(p []byte) (int, error) {
	for _, line := range strings.Split(strings.TrimRight(string(p), "\n"), "\n") {
		w.l.Print(w.prefix + line)
	}
	return len(p), nil
}

// Handler serves the WebSocket endpoint /v1/tunnel and /healthz.
func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) { _, _ = io.WriteString(w, "ok\n") })
	mux.HandleFunc("/v1/tunnel", func(w http.ResponseWriter, r *http.Request) {
		// Authentication happens inside the Noise handshake; origins don't matter to non-browsers.
		ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{InsecureSkipVerify: true})
		if err != nil {
			return
		}
		ws.SetReadLimit(1 << 20)
		s.ServeConn(websocket.NetConn(context.Background(), ws, websocket.MessageBinary))
	})
	return mux
}

// ListenAndServe serves on addr until ctx ends.
func (s *Server) ListenAndServe(ctx context.Context, addr string) error {
	srv := &http.Server{Addr: addr, Handler: s.Handler(), ReadHeaderTimeout: 15 * time.Second}
	go func() { <-ctx.Done(); _ = srv.Close() }()
	s.Log.Printf("listening on %s (host key %s)", addr, keys.EncodePublic(s.Key.Public))
	err := srv.ListenAndServe()
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}
