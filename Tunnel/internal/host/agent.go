package host

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
)

// AgentLabel is the launchd label of the per-user host service.
const AgentLabel = "com.0rg4n1z4t10n.apple-device-tunnel"

func agentPlistPath() string {
	home, _ := os.UserHomeDir()
	return filepath.Join(home, "Library", "LaunchAgents", AgentLabel+".plist")
}

// InstallAgent writes a per-user LaunchAgent that runs `host serve` at login and keeps it running,
// and starts it. It runs as the user (not root), so it sees the same devices, pairings and
// Xcode as the user does. Logs go to the tunnel folder.
func InstallAgent(p Paths, binary string, extra []string) (string, error) {
	if runtime.GOOS != "darwin" {
		return "", fmt.Errorf("the host service is for macOS")
	}
	logDir := filepath.Join(p.Dir, "logs")
	if err := os.MkdirAll(logDir, 0o700); err != nil {
		return "", err
	}
	args := "<string>" + xmlEscape(binary) + "</string><string>host</string><string>serve</string>"
	for _, a := range extra {
		args += "<string>" + xmlEscape(a) + "</string>"
	}
	plist := `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>` + AgentLabel + `</string>
<key>ProgramArguments</key><array>` + args + `</array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><true/>
<key>ProcessType</key><string>Interactive</string>
<key>StandardOutPath</key><string>` + xmlEscape(filepath.Join(logDir, "host.log")) + `</string>
<key>StandardErrorPath</key><string>` + xmlEscape(filepath.Join(logDir, "host.log")) + `</string>
</dict></plist>
`
	path := agentPlistPath()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return "", err
	}
	if err := os.WriteFile(path, []byte(plist), 0o644); err != nil {
		return "", err
	}
	domain := "gui/" + strconv.Itoa(os.Getuid())
	_ = exec.Command("/bin/launchctl", "bootout", domain+"/"+AgentLabel).Run()
	if out, err := exec.Command("/bin/launchctl", "bootstrap", domain, path).CombinedOutput(); err != nil {
		return path, fmt.Errorf("launchctl bootstrap: %v: %s", err, out)
	}
	return path, nil
}

// UninstallAgent stops the service and removes its plist.
func UninstallAgent() error {
	if runtime.GOOS != "darwin" {
		return fmt.Errorf("the host service is for macOS")
	}
	_ = exec.Command("/bin/launchctl", "bootout", "gui/"+strconv.Itoa(os.Getuid())+"/"+AgentLabel).Run()
	err := os.Remove(agentPlistPath())
	if os.IsNotExist(err) {
		return nil
	}
	return err
}

func xmlEscape(s string) string {
	r := []rune{}
	for _, c := range s {
		switch c {
		case '&':
			r = append(r, []rune("&amp;")...)
		case '<':
			r = append(r, []rune("&lt;")...)
		case '>':
			r = append(r, []rune("&gt;")...)
		default:
			r = append(r, c)
		}
	}
	return string(r)
}
