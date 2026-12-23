// Command apple-device-tunnel shares the Apple devices paired with a Mac with remote machines
// (Claude sandboxes, GitHub Actions runners) over an end-to-end encrypted, authenticated tunnel.
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"

	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/auth"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/client"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/frontdoor"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/host"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/keys"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/relay"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/wire"
)

var version = "dev"

const usage = `apple-device-tunnel %s: share a Mac's Apple devices with remote machines.

On the Mac (host):
  host init [--name N] [--listen ADDR]     make the host key and host.json; prints the host key
  host show                                 the host key, audience and client rules
  host allow-key NAME PUBKEY [rule flags]   let a client key in (from "keygen" on the client)
  host allow-github NAME OWNER/REPO [--ref P]... [--event E]... [--workflow P]... [rule flags]
                                            let that repository's Actions jobs in (OIDC)
  host revoke NAME                          remove a client rule
  host devices                              what the host can share right now
  host serve [--listen ADDR] [--relay WSS --relay-token T]
  host front-door cloudflare-quick|cloudflare-named|tailscale-funnel|none [flags]
                                            give the host a public address (see README)
  host save-secret cloudflare-token|github-token   store a token from stdin in the tunnel folder
  host status                               the public address and front door state
  host install-agent [serve flags]          run "host serve" at login (per-user LaunchAgent)
  host uninstall-agent                      stop it and remove it
  rule flags: --services mcp,devices,usbmux,tcp (default mcp,devices) --devices NAME,... (default *)
              --ports 8100,9100 (tcp only)

On a remote machine (client); --url, --host-key, --key-file also come from
APPLE_DEVICE_TUNNEL_URL, APPLE_DEVICE_TUNNEL_HOST_KEY, APPLE_DEVICE_TUNNEL_KEY_FILE.
In a GitHub Actions job with "permissions: id-token: write" no key file is needed.
  keygen [--out FILE]                       make a client key; prints the public key for the host
  devices                                   the devices this client may use (JSON)
  mcp                                       stdio MCP server that is the Mac's apple-device-mcp:
                                            claude mcp add apple-devices -- apple-device-tunnel mcp
  usbmux [--listen unix:/tmp/usbmuxd.sock|127.0.0.1:27015]
                                            a usbmuxd for libimobiledevice, pymobiledevice3, go-ios
  forward -L [BIND:]LOCALPORT:DEVICE:PORT ...  device TCP ports (e.g. WebDriverAgent 8100)

Relay (optional, on any server both sides can reach):
  relay [--listen :8080] [--host-token T]   pipes encrypted sessions; never sees plaintext
`

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintf(os.Stderr, usage, version)
		os.Exit(2)
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	var err error
	switch os.Args[1] {
	case "host":
		err = hostCmd(ctx, os.Args[2:])
	case "keygen":
		err = keygenCmd(os.Args[2:])
	case "devices", "mcp", "usbmux", "forward", "check":
		err = clientCmd(ctx, os.Args[1], os.Args[2:])
	case "relay":
		err = relayCmd(ctx, os.Args[2:])
	case "version", "--version":
		fmt.Println(version)
	case "help", "-h", "--help":
		fmt.Printf(usage, version)
	default:
		fmt.Fprintf(os.Stderr, usage, version)
		os.Exit(2)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "apple-device-tunnel:", err)
		os.Exit(1)
	}
}

type multi []string

func (m *multi) String() string     { return strings.Join(*m, ",") }
func (m *multi) Set(s string) error { *m = append(*m, s); return nil }

func splitList(s string) []string {
	var out []string
	for _, x := range strings.Split(s, ",") {
		if x = strings.TrimSpace(x); x != "" {
			out = append(out, x)
		}
	}
	return out
}

type ruleFlags struct{ services, devices, ports *string }

func addRuleFlags(fs *flag.FlagSet) ruleFlags {
	return ruleFlags{
		services: fs.String("services", strings.Join(host.DefaultServices, ","), "services"),
		devices:  fs.String("devices", "*", "devices (names, identifiers, UDIDs) or *"),
		ports:    fs.String("ports", "", "allowed device ports for tcp"),
	}
}

func (r ruleFlags) apply(c *host.Client) error {
	c.Services = splitList(*r.services)
	c.Devices = splitList(*r.devices)
	for _, p := range splitList(*r.ports) {
		n, err := strconv.Atoi(p)
		if err != nil {
			return fmt.Errorf("bad port %q", p)
		}
		c.Ports = append(c.Ports, n)
	}
	return nil
}

func upsert(cfg *host.Config, c host.Client) {
	for i := range cfg.Clients {
		if cfg.Clients[i].Name == c.Name {
			cfg.Clients[i] = c
			return
		}
	}
	cfg.Clients = append(cfg.Clients, c)
}

// parseInterleaved lets flags come after positional arguments.
func parseInterleaved(fs *flag.FlagSet, args []string) ([]string, error) {
	var pos []string
	for {
		if err := fs.Parse(args); err != nil {
			return nil, err
		}
		args = fs.Args()
		if len(args) == 0 {
			return pos, nil
		}
		pos = append(pos, args[0])
		args = args[1:]
	}
}

func hostCmd(ctx context.Context, args []string) error {
	if len(args) == 0 {
		return fmt.Errorf("host needs a subcommand (init, show, allow-key, allow-github, revoke, devices, serve)")
	}
	p := host.DefaultPaths()
	sub, args := args[0], args[1:]
	switch sub {
	case "init":
		fs := flag.NewFlagSet("host init", flag.ExitOnError)
		name := fs.String("name", "", "host name shown to clients")
		listen := fs.String("listen", "", "listen address")
		_ = fs.Parse(args)
		k, created, err := keys.LoadOrCreate(p.Key())
		if err != nil {
			return err
		}
		cfg, err := host.LoadConfig(p.Config())
		if err != nil {
			if _, statErr := os.Stat(p.Config()); statErr == nil {
				return err
			}
			cfg = host.DefaultConfig()
		}
		if *name != "" {
			cfg.Name = *name
		}
		if *listen != "" {
			cfg.Listen = *listen
		}
		if err := host.SaveConfig(p.Config(), cfg); err != nil {
			return err
		}
		if created {
			fmt.Println("Made a new host key.")
		}
		printHost(p, k, cfg)
		return nil
	case "show":
		k, err := keys.Load(p.Key())
		if err != nil {
			return err
		}
		cfg, err := host.LoadConfig(p.Config())
		if err != nil {
			return err
		}
		printHost(p, k, cfg)
		b, _ := json.MarshalIndent(cfg.Clients, "", "  ")
		fmt.Printf("clients: %s\n", b)
		return nil
	case "allow-key":
		fs := flag.NewFlagSet("host allow-key", flag.ExitOnError)
		rf := addRuleFlags(fs)
		pos, err := parseInterleaved(fs, args)
		if err != nil || len(pos) != 2 {
			return fmt.Errorf("usage: host allow-key NAME PUBKEY [rule flags]")
		}
		if _, err := keys.ParsePublic(pos[1]); err != nil {
			return err
		}
		c := host.Client{Name: pos[0], Key: pos[1]}
		if err := rf.apply(&c); err != nil {
			return err
		}
		return editConfig(p, func(cfg *host.Config) { upsert(cfg, c) })
	case "allow-github":
		fs := flag.NewFlagSet("host allow-github", flag.ExitOnError)
		rf := addRuleFlags(fs)
		var refs, events, workflows multi
		fs.Var(&refs, "ref", "allowed ref pattern (repeatable), e.g. refs/heads/master")
		fs.Var(&events, "event", "allowed event (repeatable), e.g. push")
		fs.Var(&workflows, "workflow", "allowed workflow ref pattern (repeatable)")
		repoID := fs.String("repository-id", "", "pin the repository's numeric id")
		pos, err := parseInterleaved(fs, args)
		if err != nil || len(pos) != 2 {
			return fmt.Errorf("usage: host allow-github NAME OWNER/REPO [--ref P] [--event E] [--workflow P] [rule flags]")
		}
		c := host.Client{Name: pos[0], GitHub: &auth.GitHubRule{Repository: pos[1], RepositoryID: *repoID, Refs: refs, Events: events, Workflows: workflows}}
		if err := rf.apply(&c); err != nil {
			return err
		}
		return editConfig(p, func(cfg *host.Config) { upsert(cfg, c) })
	case "revoke":
		if len(args) != 1 {
			return fmt.Errorf("usage: host revoke NAME")
		}
		found := false
		err := editConfig(p, func(cfg *host.Config) {
			var kept []host.Client
			for _, c := range cfg.Clients {
				if c.Name == args[0] {
					found = true
					continue
				}
				kept = append(kept, c)
			}
			if kept == nil {
				kept = []host.Client{}
			}
			cfg.Clients = kept
		})
		if err == nil && !found {
			return fmt.Errorf("no client named %q", args[0])
		}
		return err
	case "devices":
		cfg, err := host.LoadConfig(p.Config())
		if err != nil {
			return err
		}
		var inv host.Inventory
		b, _ := json.MarshalIndent(inv.List(cfg), "", "  ")
		fmt.Println(string(b))
		return nil
	case "front-door":
		return frontDoorCmd(p, args)
	case "status":
		cfg, err := host.LoadConfig(p.Config())
		if err != nil {
			return err
		}
		k, err := keys.Load(p.Key())
		if err != nil {
			return err
		}
		printHost(p, k, cfg)
		if cfg.FrontDoor == nil {
			fmt.Println("front door:    none (only reachable at the listen address)")
			return nil
		}
		st, err := frontdoor.LoadState(p.Dir)
		if err != nil {
			fmt.Printf("front door:    %s (not started yet; run host serve or install-agent)\n", cfg.FrontDoor.Kind)
			return nil
		}
		fmt.Printf("front door:    %s, running %v since %s\n", st.Kind, st.Running, st.Since.Format("2006-01-02 15:04:05"))
		if st.URL != "" {
			fmt.Printf("public URL:    %s  (clients: APPLE_DEVICE_TUNNEL_URL=%s)\n", st.URL, st.URL)
		}
		if st.Published != "" {
			fmt.Printf("published:     %s\n", st.Published)
		}
		if st.Error != "" {
			fmt.Printf("last error:    %s\n", st.Error)
		}
		return nil
	case "save-secret":
		if len(args) != 1 || (args[0] != "cloudflare-token" && args[0] != "github-token") {
			return fmt.Errorf("usage: host save-secret cloudflare-token|github-token  (reads the value from stdin)")
		}
		b, err := io.ReadAll(io.LimitReader(os.Stdin, 64<<10))
		if err != nil {
			return err
		}
		v := strings.TrimSpace(string(b))
		if v == "" {
			return fmt.Errorf("nothing on stdin")
		}
		path := filepath.Join(p.Dir, args[0])
		if err := os.MkdirAll(p.Dir, 0o700); err != nil {
			return err
		}
		if err := os.WriteFile(path, []byte(v+"\n"), 0o600); err != nil {
			return err
		}
		fmt.Printf("Saved %s (readable only by you).\n", path)
		return nil
	case "install-agent":
		exe, err := os.Executable()
		if err != nil {
			return err
		}
		path, err := host.InstallAgent(p, exe, args)
		if err != nil {
			return err
		}
		fmt.Printf("Installed and started %s.\nIt runs `host serve %s` at login; logs: %s/logs/host.log\nStop it with `apple-device-tunnel host uninstall-agent`.\n", path, strings.Join(args, " "), p.Dir)
		return nil
	case "uninstall-agent":
		if err := host.UninstallAgent(); err != nil {
			return err
		}
		fmt.Println("Stopped and removed the host service.")
		return nil
	case "serve":
		fs := flag.NewFlagSet("host serve", flag.ExitOnError)
		listen := fs.String("listen", "", "listen address (default from host.json)")
		relayURL := fs.String("relay", "", "also serve clients through this relay (wss://...)")
		relayToken := fs.String("relay-token", os.Getenv("APPLE_DEVICE_TUNNEL_RELAY_TOKEN"), "the relay's host token")
		_ = fs.Parse(args)
		cfg, err := host.LoadConfig(p.Config())
		if err != nil {
			return err
		}
		logger := log.New(os.Stderr, "", log.LstdFlags)
		s, err := host.NewServer(p, logger)
		if err != nil {
			return err
		}
		if *relayURL == "" {
			*relayURL = cfg.Relay
		}
		if *relayURL != "" {
			go s.ServeRelay(ctx, *relayURL, *relayToken)
		}
		addr := *listen
		if addr == "" {
			addr = cfg.Listen
		}
		if cfg.FrontDoor != nil {
			if addr == "" || addr == "off" {
				return fmt.Errorf("a front door needs the host to listen on the loopback (listen in host.json)")
			}
			target := addr
			if h, port, err := net.SplitHostPort(addr); err == nil && (h == "" || h == "0.0.0.0" || h == "::") {
				target = "127.0.0.1:" + port
			}
			fd := &frontdoor.Runner{Config: *cfg.FrontDoor, Target: target, Dir: p.Dir, Log: logger}
			go fd.Run(ctx)
		}
		if addr == "" || addr == "off" {
			<-ctx.Done()
			return nil
		}
		return s.ListenAndServe(ctx, addr)
	}
	return fmt.Errorf("unknown host subcommand %q", sub)
}

func editConfig(p host.Paths, f func(*host.Config)) error {
	cfg, err := host.LoadConfig(p.Config())
	if err != nil {
		return err
	}
	f(&cfg)
	if err := host.SaveConfig(p.Config(), cfg); err != nil {
		return err
	}
	fmt.Printf("Saved %s. New sessions use it at once.\n", p.Config())
	return nil
}

func printHost(p host.Paths, k keys.Pair, cfg host.Config) {
	fmt.Printf("host key:      %s\n", keys.EncodePublic(k.Public))
	fmt.Printf("host id:       %s\n", keys.Fingerprint(k.Public))
	fmt.Printf("OIDC audience: %s\n", keys.Audience(k.Public))
	fmt.Printf("config:        %s\n", p.Config())
	fmt.Printf("listen:        %s (WebSocket path /v1/tunnel)\n", cfg.Listen)
}

func keygenCmd(args []string) error {
	fs := flag.NewFlagSet("keygen", flag.ExitOnError)
	out := fs.String("out", os.Getenv("APPLE_DEVICE_TUNNEL_KEY_FILE"), "where to save the key")
	_ = fs.Parse(args)
	if *out == "" {
		return fmt.Errorf("keygen needs --out FILE (or APPLE_DEVICE_TUNNEL_KEY_FILE)")
	}
	k, created, err := keys.LoadOrCreate(*out)
	if err != nil {
		return err
	}
	if created {
		fmt.Fprintf(os.Stderr, "Saved a new client key in %s\n", *out)
	}
	fmt.Println(keys.EncodePublic(k.Public))
	return nil
}

func clientCmd(ctx context.Context, sub string, args []string) error {
	fs := flag.NewFlagSet(sub, flag.ExitOnError)
	var o client.Options
	fs.StringVar(&o.URL, "url", "", "host address (wss://...)")
	hostKey := fs.String("host-key", "", "the host's public key (adtpub1:...)")
	fs.StringVar(&o.KeyFile, "key-file", "", "this client's key file")
	fs.BoolVar(&o.GitHub, "github-oidc", false, "authenticate with the Actions job's OIDC token")
	listen := fs.String("listen", "unix:/tmp/apple-device-tunnel-usbmuxd.sock", "usbmux: local listen address")
	var forwards multi
	fs.Var(&forwards, "L", "forward: [BIND:]LOCALPORT:DEVICE:PORT (repeatable)")
	_ = fs.Parse(args)
	if *hostKey != "" {
		k, err := keys.ParsePublic(*hostKey)
		if err != nil {
			return err
		}
		o.HostKey = k
	}
	if err := o.FromEnv(); err != nil {
		return err
	}
	if o.Name == "" {
		h, _ := os.Hostname()
		o.Name = h
	}
	c := client.New(o)
	defer c.Close()
	switch sub {
	case "devices", "check":
		d, err := c.Devices(ctx)
		if err != nil {
			return err
		}
		var pretty any
		_ = json.Unmarshal(d, &pretty)
		b, _ := json.MarshalIndent(map[string]any{"host": c.Welcome.Host, "client": c.Welcome.Name, "services": c.Welcome.Services, "devices": pretty}, "", "  ")
		fmt.Println(string(b))
		return nil
	case "mcp":
		return c.Stdio(ctx, os.Stdin, os.Stdout)
	case "usbmux":
		return c.Listen(ctx, *listen, wire.Request{Service: "usbmux"}, func(a net.Addr) {
			addr := a.String()
			if a.Network() == "unix" {
				addr = "UNIX:" + addr
			}
			fmt.Fprintf(os.Stderr, "usbmuxd ready. Use: export USBMUXD_SOCKET_ADDRESS=%s  (pymobiledevice3: --usbmux %s)\n", addr, strings.TrimPrefix(addr, "UNIX:"))
		})
	case "forward":
		if len(forwards) == 0 {
			return fmt.Errorf("forward needs -L [BIND:]LOCALPORT:DEVICE:PORT")
		}
		errs := make(chan error, len(forwards))
		for _, f := range forwards {
			bind, dev, port, err := parseForward(f)
			if err != nil {
				return err
			}
			go func() {
				errs <- c.Listen(ctx, bind, wire.Request{Service: "tcp", Device: dev, Port: port}, func(a net.Addr) {
					fmt.Fprintf(os.Stderr, "%s -> %s port %d\n", a, dev, port)
				})
			}()
		}
		return <-errs
	}
	return nil
}

// parseForward reads [BIND:]LOCALPORT:DEVICE:PORT. DEVICE may hold colons only if bracketed.
func parseForward(s string) (bind, device string, port int, err error) {
	parts := strings.Split(s, ":")
	if len(parts) < 3 {
		return "", "", 0, fmt.Errorf("bad -L %q", s)
	}
	port, err = strconv.Atoi(parts[len(parts)-1])
	if err != nil {
		return "", "", 0, fmt.Errorf("bad device port in %q", s)
	}
	device = parts[len(parts)-2]
	local := parts[:len(parts)-2]
	switch len(local) {
	case 1:
		bind = "127.0.0.1:" + local[0]
	case 2:
		bind = local[0] + ":" + local[1]
	default:
		return "", "", 0, fmt.Errorf("bad -L %q", s)
	}
	return bind, device, port, nil
}

func relayCmd(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("relay", flag.ExitOnError)
	listen := fs.String("listen", ":8080", "listen address")
	token := fs.String("host-token", os.Getenv("RELAY_TOKEN"), "token hosts must send")
	_ = fs.Parse(args)
	r := &relay.Relay{HostToken: *token, Log: log.New(os.Stderr, "relay ", log.LstdFlags)}
	srv := &http.Server{Addr: *listen, Handler: r.Handler()}
	go func() { <-ctx.Done(); _ = srv.Close() }()
	r.Log.Printf("listening on %s", *listen)
	if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		return err
	}
	return nil
}

func frontDoorCmd(p host.Paths, args []string) error {
	if len(args) == 0 {
		return fmt.Errorf("usage: host front-door %s|none [flags]", strings.Join(frontdoor.Kinds, "|"))
	}
	kind, args := args[0], args[1:]
	if kind == "none" {
		return editConfig(p, func(cfg *host.Config) { cfg.FrontDoor = nil })
	}
	fs := flag.NewFlagSet("host front-door "+kind, flag.ExitOnError)
	fd := frontdoor.Config{Kind: kind}
	fs.StringVar(&fd.Command, "command", "", "path to cloudflared or tailscale")
	fs.StringVar(&fd.Hostname, "hostname", "", "cloudflare-named: the public hostname")
	useToken := fs.Bool("token", false, "cloudflare-named: use the token saved with `host save-secret cloudflare-token`")
	fs.StringVar(&fd.Tunnel, "tunnel", "", "cloudflare-named: a locally made tunnel's name or id")
	fs.StringVar(&fd.CredentialsFile, "credentials-file", "", "cloudflare-named: that tunnel's credentials JSON")
	fs.IntVar(&fd.HTTPSPort, "https-port", 0, "tailscale-funnel: 443, 8443 or 10000")
	ghVar := fs.String("publish-github-variable", "", "owner/repo/NAME: keep this Actions variable set to the address (token from `host save-secret github-token`)")
	var pubCmd multi
	fs.Var(&pubCmd, "publish-command", "a command run with APPLE_DEVICE_TUNNEL_PUBLIC_URL when the address changes (repeat for each argument)")
	_ = fs.Parse(args)
	if *useToken {
		fd.TokenFile = filepath.Join(p.Dir, "cloudflare-token")
	}
	if *ghVar != "" || len(pubCmd) > 0 {
		fd.Publish = &frontdoor.Publish{Command: pubCmd}
		if *ghVar != "" {
			fd.Publish.GitHubVariable = *ghVar
			fd.Publish.GitHubTokenFile = filepath.Join(p.Dir, "github-token")
		}
	}
	if err := fd.Validate(); err != nil {
		return err
	}
	if err := editConfig(p, func(cfg *host.Config) { cfg.FrontDoor = &fd }); err != nil {
		return err
	}
	fmt.Println("The front door starts with the next `host serve` (restart the service if it runs).")
	return nil
}
