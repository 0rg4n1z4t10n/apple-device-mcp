// Package paths finds the tunnel's own state folder.
//
// The tunnel keeps everything under the same app-specific folder as the MCP server:
// ~/Library/Application Support/apple-device-mcp/tunnel on macOS. APPLE_DEVICE_MCP_DATA moves the
// whole folder, as it does for the server. On Linux (clients, tests) the folder is
// $XDG_DATA_HOME/apple-device-mcp/tunnel, never a generic dotfile in the home folder.
package paths

import (
	"os"
	"path/filepath"
	"runtime"
)

// DataDir is the app's data folder (the parent of the tunnel folder).
func DataDir() string {
	if d := os.Getenv("APPLE_DEVICE_MCP_DATA"); d != "" {
		return d
	}
	home, _ := os.UserHomeDir()
	if runtime.GOOS == "darwin" {
		return filepath.Join(home, "Library", "Application Support", "apple-device-mcp")
	}
	if x := os.Getenv("XDG_DATA_HOME"); x != "" {
		return filepath.Join(x, "apple-device-mcp")
	}
	return filepath.Join(home, ".local", "share", "apple-device-mcp")
}

// TunnelDir is where the tunnel keeps its keys and host configuration.
func TunnelDir() string { return filepath.Join(DataDir(), "tunnel") }
