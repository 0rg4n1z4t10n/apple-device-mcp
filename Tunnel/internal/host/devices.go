package host

import (
	"encoding/json"
	"net"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"

	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/usbmux"
)

// Device is one device the host can share.
type Device struct {
	Name       string   `json:"name"`
	Identifier string   `json:"identifier,omitempty"` // CoreDevice identifier
	UDID       string   `json:"udid,omitempty"`
	Platform   string   `json:"platform,omitempty"`
	Model      string   `json:"model,omitempty"`
	OSVersion  string   `json:"osVersion,omitempty"`
	TunnelIP   string   `json:"tunnelIPAddress,omitempty"` // CoreDevice tunnel (Xcode's), reachable from the host
	TunnelUp   bool     `json:"tunnelConnected,omitempty"`
	Addresses  []string `json:"addresses,omitempty"` // LAN addresses from host.json
	Usbmux     string   `json:"usbmux,omitempty"`    // "USB" or "Network" when usbmuxd lists it
}

// matches says whether q names this device.
func (d Device) matches(q string) bool {
	if q == "*" {
		return true
	}
	return q != "" && (strings.EqualFold(d.Name, q) || d.Identifier == q || strings.EqualFold(d.UDID, q))
}

// Inventory lists devices from devicectl, usbmuxd and host.json, cached briefly.
type Inventory struct {
	mu     sync.Mutex
	cached []Device
	at     time.Time
}

func (inv *Inventory) List(c Config) []Device {
	inv.mu.Lock()
	defer inv.mu.Unlock()
	if inv.cached != nil && time.Since(inv.at) < 10*time.Second {
		return inv.cached
	}
	var out []Device
	byUDID := map[string]int{}
	add := func(d Device) {
		if d.UDID != "" {
			if i, ok := byUDID[strings.ToUpper(d.UDID)]; ok {
				merge(&out[i], d)
				return
			}
			byUDID[strings.ToUpper(d.UDID)] = len(out)
		}
		out = append(out, d)
	}
	for _, d := range devicectlDevices(c.Devicectl) {
		add(d)
	}
	for _, d := range usbmuxDevices(c.UsbmuxdSocket) {
		add(d)
	}
	for _, s := range c.Devices {
		d := Device{Name: s.Name, UDID: s.UDID, Addresses: s.Addresses}
		merged := false
		for i := range out {
			if (s.UDID != "" && strings.EqualFold(out[i].UDID, s.UDID)) || strings.EqualFold(out[i].Name, s.Name) {
				out[i].Addresses = append(out[i].Addresses, s.Addresses...)
				merged = true
				break
			}
		}
		if !merged {
			add(d)
		}
	}
	inv.cached, inv.at = out, time.Now()
	return out
}

func merge(dst *Device, src Device) {
	if dst.Name == "" {
		dst.Name = src.Name
	}
	if dst.Usbmux == "" {
		dst.Usbmux = src.Usbmux
	}
	dst.Addresses = append(dst.Addresses, src.Addresses...)
}

func devicectlDevices(cmd []string) []Device {
	if len(cmd) == 0 {
		return nil
	}
	f, err := os.CreateTemp("", "adt-devices-*.json")
	if err != nil {
		return nil
	}
	path := f.Name()
	f.Close()
	defer os.Remove(path)
	args := append(append([]string{}, cmd[1:]...), "list", "devices", "--json-output", path)
	c := exec.Command(cmd[0], args...)
	done := make(chan error, 1)
	if err := c.Start(); err != nil {
		return nil
	}
	go func() { done <- c.Wait() }()
	select {
	case err := <-done:
		if err != nil {
			return nil
		}
	case <-time.After(30 * time.Second):
		_ = c.Process.Kill()
		return nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var root struct {
		Result struct {
			Devices []struct {
				Identifier       string `json:"identifier"`
				DeviceProperties struct {
					Name      string `json:"name"`
					OSVersion string `json:"osVersionNumber"`
				} `json:"deviceProperties"`
				HardwareProperties struct {
					UDID          string `json:"udid"`
					Platform      string `json:"platform"`
					MarketingName string `json:"marketingName"`
				} `json:"hardwareProperties"`
				ConnectionProperties struct {
					TunnelState     string `json:"tunnelState"`
					TunnelIPAddress string `json:"tunnelIPAddress"`
				} `json:"connectionProperties"`
			} `json:"devices"`
		} `json:"result"`
	}
	if json.Unmarshal(data, &root) != nil {
		return nil
	}
	var out []Device
	for _, d := range root.Result.Devices {
		out = append(out, Device{
			Name: d.DeviceProperties.Name, Identifier: d.Identifier, UDID: d.HardwareProperties.UDID,
			Platform: d.HardwareProperties.Platform, Model: d.HardwareProperties.MarketingName,
			OSVersion: d.DeviceProperties.OSVersion, TunnelIP: d.ConnectionProperties.TunnelIPAddress,
			TunnelUp: d.ConnectionProperties.TunnelState == "connected",
		})
	}
	return out
}

func usbmuxDevices(socket string) []Device {
	if socket == "" {
		return nil
	}
	c, err := net.DialTimeout("unix", socket, 3*time.Second)
	if err != nil {
		return nil
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(5 * time.Second))
	if usbmux.Write(c, usbmux.Message{Tag: 1, Body: map[string]any{"MessageType": "ListDevices", "ProgName": "apple-device-tunnel"}}) != nil {
		return nil
	}
	m, err := usbmux.Read(c)
	if err != nil {
		return nil
	}
	list, _ := m.Body["DeviceList"].([]any)
	var out []Device
	for _, e := range list {
		entry, _ := e.(map[string]any)
		p, _ := entry["Properties"].(map[string]any)
		serial, _ := p["SerialNumber"].(string)
		ct, _ := p["ConnectionType"].(string)
		if serial != "" {
			out = append(out, Device{UDID: serial, Usbmux: ct})
		}
	}
	return out
}
