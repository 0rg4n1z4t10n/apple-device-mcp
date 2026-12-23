// Package host is the side of the tunnel that runs on the Mac the devices are paired with.
package host

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/auth"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/frontdoor"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/keys"
	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/paths"
)

// Services a client can be given.
const (
	SvcMCP     = "mcp"     // a private apple-device-mcp process per stream
	SvcDevices = "devices" // the host's device list
	SvcUsbmux  = "usbmux"  // usbmuxd, with the device's pair record (full trust of that device)
	SvcTCP     = "tcp"     // a TCP port on a device (CoreDevice tunnel address or LAN address)
)

// AllServices is every service name.
var AllServices = []string{SvcMCP, SvcDevices, SvcUsbmux, SvcTCP}

// DefaultServices is what a new client gets when none are named: driving devices through the MCP
// server, with no raw access to device protocols or pair records.
var DefaultServices = []string{SvcMCP, SvcDevices}

// Client is one rule that lets a client in.
type Client struct {
	Name     string           `json:"name"`
	Key      string           `json:"key,omitempty"`    // adtpub1:... for key clients
	GitHub   *auth.GitHubRule `json:"github,omitempty"` // for Actions jobs
	Services []string         `json:"services"`
	Devices  []string         `json:"devices"`         // names, identifiers or UDIDs; "*" for all
	Ports    []int            `json:"ports,omitempty"` // tcp: allowed device ports; empty for any
	Disabled bool             `json:"disabled,omitempty"`
}

// StaticDevice describes a device by hand, e.g. an Apple TV's LAN address for Companion and AirPlay.
type StaticDevice struct {
	Name      string   `json:"name"`
	UDID      string   `json:"udid,omitempty"`
	Addresses []string `json:"addresses"`
}

// Config is host.json.
type Config struct {
	Name   string `json:"name"`
	Listen string `json:"listen"`
	Relay  string `json:"relay,omitempty"`
	// FrontDoor gives the host a public address (Cloudflare named or quick tunnel, Tailscale Funnel).
	FrontDoor     *frontdoor.Config `json:"front_door,omitempty"`
	MCPCommand    []string          `json:"mcp_command"`
	UsbmuxdSocket string            `json:"usbmuxd_socket"`
	Devicectl     []string          `json:"devicectl"`
	Devices       []StaticDevice    `json:"devices,omitempty"`
	// MCPDeviceFilter says the MCP server enforces APPLE_DEVICE_MCP_ALLOWED_DEVICES (comma-separated
	// names, identifiers or UDIDs; apple-device-mcp 0.0.11 and later), so clients limited to some
	// devices may use the mcp service. On by default.
	MCPDeviceFilter bool     `json:"mcp_device_filter"`
	Clients         []Client `json:"clients"`
	// GitHubJWKS overrides the GitHub OIDC key URL and issuer (tests only).
	GitHubIssuer string `json:"github_issuer,omitempty"`
	GitHubJWKS   string `json:"github_jwks,omitempty"`
}

// Paths of the host's files.
type Paths struct{ Dir string }

// DefaultPaths uses the app's own folder.
func DefaultPaths() Paths      { return Paths{Dir: paths.TunnelDir()} }
func (p Paths) Config() string { return filepath.Join(p.Dir, "host.json") }
func (p Paths) Key() string    { return filepath.Join(p.Dir, "host.key") }

// DefaultConfig is a new host.json: listens only on the loopback, no clients.
func DefaultConfig() Config {
	name, _ := os.Hostname()
	return Config{
		Name:            name,
		Listen:          "127.0.0.1:7461",
		MCPCommand:      []string{"/usr/local/bin/apple-device-mcp"},
		UsbmuxdSocket:   "/var/run/usbmuxd",
		Devicectl:       []string{"/usr/bin/xcrun", "devicectl"},
		MCPDeviceFilter: true,
		Clients:         []Client{},
	}
}

// LoadConfig reads host.json.
func LoadConfig(path string) (Config, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return Config{}, fmt.Errorf("%s doesn't exist yet; run `apple-device-tunnel host init`", path)
		}
		return Config{}, err
	}
	c := DefaultConfig()
	if err := json.Unmarshal(data, &c); err != nil {
		return Config{}, fmt.Errorf("%s: %w", path, err)
	}
	return c, c.Validate()
}

// SaveConfig writes host.json (0600).
func SaveConfig(path string, c Config) error {
	if err := c.Validate(); err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	data, _ := json.MarshalIndent(c, "", "  ")
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, append(data, '\n'), 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// Validate checks the rules make sense.
func (c Config) Validate() error {
	if c.FrontDoor != nil {
		if err := c.FrontDoor.Validate(); err != nil {
			return fmt.Errorf("front_door: %w", err)
		}
	}
	seen := map[string]bool{}
	for _, cl := range c.Clients {
		if cl.Name == "" {
			return errors.New("every client needs a name")
		}
		if seen[cl.Name] {
			return fmt.Errorf("client %q appears twice", cl.Name)
		}
		seen[cl.Name] = true
		if (cl.Key == "") == (cl.GitHub == nil) {
			return fmt.Errorf("client %q needs exactly one of key or github", cl.Name)
		}
		if cl.Key != "" {
			if _, err := keys.ParsePublic(cl.Key); err != nil {
				return fmt.Errorf("client %q: %w", cl.Name, err)
			}
		}
		if cl.GitHub != nil && !strings.Contains(cl.GitHub.Repository, "/") {
			return fmt.Errorf("client %q: github.repository must be owner/name", cl.Name)
		}
		for _, s := range cl.Services {
			if !contains(AllServices, s) {
				return fmt.Errorf("client %q: unknown service %q (have %s)", cl.Name, s, strings.Join(AllServices, ", "))
			}
		}
		if len(cl.Devices) == 0 {
			return fmt.Errorf("client %q: list the devices it may use, or \"*\"", cl.Name)
		}
	}
	return nil
}

func contains(list []string, s string) bool {
	for _, x := range list {
		if x == s {
			return true
		}
	}
	return false
}
