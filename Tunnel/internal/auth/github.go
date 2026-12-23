// Package auth checks GitHub Actions OIDC tokens and the host's client rules.
package auth

import (
	"crypto"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"net/http"
	"path"
	"strings"
	"sync"
	"time"
)

// GitHubIssuer is the issuer of GitHub Actions OIDC tokens.
const GitHubIssuer = "https://token.actions.githubusercontent.com"

// Claims are the GitHub Actions token claims the host's rules look at.
type Claims struct {
	Issuer          string   `json:"iss"`
	Audience        audience `json:"aud"`
	Subject         string   `json:"sub"`
	Expires         int64    `json:"exp"`
	NotBefore       int64    `json:"nbf"`
	IssuedAt        int64    `json:"iat"`
	Repository      string   `json:"repository"`
	RepositoryID    string   `json:"repository_id"`
	RepositoryOwner string   `json:"repository_owner"`
	Ref             string   `json:"ref"`
	EventName       string   `json:"event_name"`
	WorkflowRef     string   `json:"workflow_ref"`
	JobWorkflowRef  string   `json:"job_workflow_ref"`
	Environment     string   `json:"environment"`
	Actor           string   `json:"actor"`
	RunID           string   `json:"run_id"`
	RunnerEnv       string   `json:"runner_environment"`
}

type audience []string

func (a *audience) UnmarshalJSON(b []byte) error {
	var one string
	if err := json.Unmarshal(b, &one); err == nil {
		*a = []string{one}
		return nil
	}
	var many []string
	if err := json.Unmarshal(b, &many); err != nil {
		return err
	}
	*a = many
	return nil
}

// GitHubRule is one host rule that lets matching Actions jobs in.
type GitHubRule struct {
	Repository   string   `json:"repository"`              // owner/name, required
	RepositoryID string   `json:"repository_id,omitempty"` // pins the repo against delete-and-recreate
	Refs         []string `json:"refs,omitempty"`          // glob patterns on ref, e.g. refs/heads/master
	Events       []string `json:"events,omitempty"`        // event_name allow list
	Workflows    []string `json:"workflows,omitempty"`     // glob patterns on job_workflow_ref / workflow_ref
	Environments []string `json:"environments,omitempty"`  // deployment environments
}

// Match says why claims don't satisfy r, or nil if they do.
func (r GitHubRule) Match(c Claims) error {
	if !strings.EqualFold(c.Repository, r.Repository) {
		return fmt.Errorf("repository %q is not allowed", c.Repository)
	}
	if r.RepositoryID != "" && c.RepositoryID != r.RepositoryID {
		return errors.New("repository id does not match")
	}
	events := r.Events
	if len(events) == 0 {
		// Never by default: these run with secrets-level trust on code a fork can influence.
		if c.EventName == "pull_request_target" || c.EventName == "workflow_run" {
			return fmt.Errorf("event %q is not allowed unless the rule lists it", c.EventName)
		}
	} else if !contains(events, c.EventName) {
		return fmt.Errorf("event %q is not allowed", c.EventName)
	}
	if len(r.Refs) > 0 && !globAny(r.Refs, c.Ref) {
		return fmt.Errorf("ref %q is not allowed", c.Ref)
	}
	if len(r.Workflows) > 0 && !globAny(r.Workflows, c.JobWorkflowRef) && !globAny(r.Workflows, c.WorkflowRef) {
		return fmt.Errorf("workflow %q is not allowed", c.WorkflowRef)
	}
	if len(r.Environments) > 0 && !contains(r.Environments, c.Environment) {
		return fmt.Errorf("environment %q is not allowed", c.Environment)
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

// globAny matches path-style globs; "**" at the end matches the rest.
func globAny(patterns []string, s string) bool {
	for _, p := range patterns {
		if strings.HasSuffix(p, "**") && strings.HasPrefix(s, strings.TrimSuffix(p, "**")) {
			return true
		}
		if ok, _ := path.Match(p, s); ok {
			return true
		}
	}
	return false
}

// Verifier checks RS256 tokens against an issuer's JWKS, with caching.
type Verifier struct {
	Issuer  string
	JWKSURL string
	Client  *http.Client
	Now     func() time.Time

	mu      sync.Mutex
	keys    map[string]*rsa.PublicKey
	fetched time.Time
}

// NewGitHubVerifier verifies GitHub Actions tokens.
func NewGitHubVerifier() *Verifier {
	return &Verifier{Issuer: GitHubIssuer, JWKSURL: GitHubIssuer + "/.well-known/jwks"}
}

func (v *Verifier) now() time.Time {
	if v.Now != nil {
		return v.Now()
	}
	return time.Now()
}

func (v *Verifier) key(kid string) (*rsa.PublicKey, error) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if k, ok := v.keys[kid]; ok && time.Since(v.fetched) < 6*time.Hour {
		return k, nil
	}
	if time.Since(v.fetched) < 30*time.Second && v.keys != nil {
		if k, ok := v.keys[kid]; ok {
			return k, nil
		}
		return nil, fmt.Errorf("unknown signing key %q", kid)
	}
	c := v.Client
	if c == nil {
		c = &http.Client{Timeout: 15 * time.Second}
	}
	resp, err := c.Get(v.JWKSURL)
	if err != nil {
		return nil, fmt.Errorf("could not fetch the issuer's keys: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("could not fetch the issuer's keys: HTTP %d", resp.StatusCode)
	}
	var set struct {
		Keys []struct {
			Kty, Kid, N, E string
		} `json:"keys"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&set); err != nil {
		return nil, err
	}
	m := map[string]*rsa.PublicKey{}
	for _, k := range set.Keys {
		if k.Kty != "RSA" {
			continue
		}
		n, err1 := base64.RawURLEncoding.DecodeString(k.N)
		e, err2 := base64.RawURLEncoding.DecodeString(k.E)
		if err1 != nil || err2 != nil {
			continue
		}
		m[k.Kid] = &rsa.PublicKey{N: new(big.Int).SetBytes(n), E: int(new(big.Int).SetBytes(e).Int64())}
	}
	v.keys, v.fetched = m, time.Now()
	if k, ok := m[kid]; ok {
		return k, nil
	}
	return nil, fmt.Errorf("unknown signing key %q", kid)
}

// Verify checks the token's signature, issuer, audience and times, and returns its claims.
func (v *Verifier) Verify(token, wantAudience string) (Claims, error) {
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return Claims{}, errors.New("not a JWT")
	}
	hb, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return Claims{}, errors.New("bad JWT header")
	}
	var h struct{ Alg, Kid string }
	if err := json.Unmarshal(hb, &h); err != nil || h.Alg != "RS256" {
		return Claims{}, errors.New("token must be RS256")
	}
	sig, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil {
		return Claims{}, errors.New("bad JWT signature encoding")
	}
	pub, err := v.key(h.Kid)
	if err != nil {
		return Claims{}, err
	}
	sum := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if err := rsa.VerifyPKCS1v15(pub, crypto.SHA256, sum[:], sig); err != nil {
		return Claims{}, errors.New("token signature is not valid")
	}
	pb, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return Claims{}, errors.New("bad JWT payload")
	}
	var c Claims
	if err := json.Unmarshal(pb, &c); err != nil {
		return Claims{}, err
	}
	if c.Issuer != v.Issuer {
		return Claims{}, fmt.Errorf("issuer %q is not trusted", c.Issuer)
	}
	if !contains(c.Audience, wantAudience) {
		return Claims{}, fmt.Errorf("token audience must be %q", wantAudience)
	}
	now := v.now().Unix()
	if c.Expires == 0 || now > c.Expires+30 {
		return Claims{}, errors.New("token has expired")
	}
	if c.NotBefore != 0 && now+60 < c.NotBefore {
		return Claims{}, errors.New("token is not valid yet")
	}
	return c, nil
}
