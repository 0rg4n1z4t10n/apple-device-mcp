package client

import (
	"testing"
)

func TestNormalizeURL(t *testing.T) {
	for in, want := range map[string]string{
		"https://word-word.trycloudflare.com": "wss://word-word.trycloudflare.com/v1/tunnel",
		"https://mac.tail1.ts.net:8443/":      "wss://mac.tail1.ts.net:8443/v1/tunnel",
		"wss://relay.example/v1/connect/abc":  "wss://relay.example/v1/connect/abc",
		"http://127.0.0.1:7461":               "ws://127.0.0.1:7461/v1/tunnel",
	} {
		got, err := NormalizeURL(in)
		if err != nil || got != want {
			t.Errorf("%s -> %s %v", in, got, err)
		}
	}
	if _, err := NormalizeURL("ftp://x"); err == nil {
		t.Error("ftp accepted")
	}
}

// A GitHub Actions runner doesn't switch a client to OIDC by itself: keys are the default.
func TestKeysAreTheDefault(t *testing.T) {
	t.Setenv("ACTIONS_ID_TOKEN_REQUEST_URL", "https://example.invalid/token")
	t.Setenv("APPLE_DEVICE_TUNNEL_KEY_FILE", "")
	t.Setenv("APPLE_DEVICE_TUNNEL_AUTH", "")
	o := Options{URL: "https://x.trycloudflare.com", HostKey: make([]byte, 32)}
	if err := o.FromEnv(); err == nil || o.GitHub {
		t.Fatalf("OIDC was assumed: %v %+v", err, o)
	}
	t.Setenv("APPLE_DEVICE_TUNNEL_AUTH", "github-oidc")
	o = Options{URL: "https://x.trycloudflare.com", HostKey: make([]byte, 32)}
	if err := o.FromEnv(); err != nil || !o.GitHub {
		t.Fatalf("asked for OIDC: %v %+v", err, o)
	}
}
