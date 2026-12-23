package client

import (
	"context"
	"net/http"
	"net/http/httptest"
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

func TestResolveGitHubVariable(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/repos/o/r/actions/variables/TUNNEL_URL" || r.Header.Get("Authorization") != "Bearer t" {
			http.Error(w, "no", 404)
			return
		}
		_, _ = w.Write([]byte(`{"name":"TUNNEL_URL","value":"https://a-b.trycloudflare.com"}`))
	}))
	defer srv.Close()
	t.Setenv("GITHUB_API_URL", srv.URL)
	t.Setenv("GITHUB_TOKEN", "t")
	got, err := ResolveURL(context.Background(), "github-variable:o/r/TUNNEL_URL")
	if err != nil || got != "https://a-b.trycloudflare.com" {
		t.Fatalf("%s %v", got, err)
	}
	if got, _ := ResolveURL(context.Background(), "wss://x"); got != "wss://x" {
		t.Fatal(got)
	}
}
