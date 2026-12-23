// Package keys holds the X25519 static keys that identify a tunnel host or client.
package keys

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/flynn/noise"
)

const (
	pubPrefix  = "adtpub1:"
	privPrefix = "adtkey1:"
)

var b64 = base64.RawURLEncoding

// Pair is a static Noise key pair.
type Pair struct {
	Private []byte
	Public  []byte
}

// Generate makes a new key pair.
func Generate() (Pair, error) {
	kp, err := noise.DH25519.GenerateKeypair(rand.Reader)
	if err != nil {
		return Pair{}, err
	}
	return Pair{Private: kp.Private, Public: kp.Public}, nil
}

// DHKey converts the pair for the noise package.
func (p Pair) DHKey() noise.DHKey { return noise.DHKey{Private: p.Private, Public: p.Public} }

// EncodePublic writes a public key as text, e.g. "adtpub1:...".
func EncodePublic(pub []byte) string { return pubPrefix + b64.EncodeToString(pub) }

// ParsePublic reads a public key written by EncodePublic.
func ParsePublic(s string) ([]byte, error) {
	s = strings.TrimSpace(s)
	if !strings.HasPrefix(s, pubPrefix) {
		return nil, fmt.Errorf("a public key starts with %q", pubPrefix)
	}
	b, err := b64.DecodeString(strings.TrimPrefix(s, pubPrefix))
	if err != nil || len(b) != 32 {
		return nil, errors.New("the public key is not 32 bytes of base64url")
	}
	return b, nil
}

// Fingerprint is a short, stable name for a public key: the first 16 bytes of its SHA-256, hex.
func Fingerprint(pub []byte) string {
	h := sha256.Sum256(pub)
	return hex.EncodeToString(h[:16])
}

type fileFormat struct {
	Private string `json:"private"`
	Public  string `json:"public"`
}

// Save writes the pair to path with mode 0600, creating its folder (0700).
func Save(path string, p Pair) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	data, _ := json.MarshalIndent(fileFormat{Private: privPrefix + b64.EncodeToString(p.Private), Public: EncodePublic(p.Public)}, "", "  ")
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, append(data, '\n'), 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// Load reads a pair written by Save.
func Load(path string) (Pair, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return Pair{}, err
	}
	var f fileFormat
	if err := json.Unmarshal(data, &f); err != nil {
		return Pair{}, fmt.Errorf("%s: %w", path, err)
	}
	priv, err := b64.DecodeString(strings.TrimPrefix(f.Private, privPrefix))
	if err != nil || len(priv) != 32 || !strings.HasPrefix(f.Private, privPrefix) {
		return Pair{}, fmt.Errorf("%s: bad private key", path)
	}
	pub, err := ParsePublic(f.Public)
	if err != nil {
		return Pair{}, fmt.Errorf("%s: %w", path, err)
	}
	return Pair{Private: priv, Public: pub}, nil
}

// LoadOrCreate loads the pair at path, or makes and saves a new one. created says which.
func LoadOrCreate(path string) (p Pair, created bool, err error) {
	p, err = Load(path)
	if err == nil {
		return p, false, nil
	}
	if !errors.Is(err, os.ErrNotExist) {
		return Pair{}, false, err
	}
	p, err = Generate()
	if err != nil {
		return Pair{}, false, err
	}
	return p, true, Save(path, p)
}

// Audience is the GitHub OIDC audience that binds a token to one host key, so a token minted for
// this host can't be replayed against another.
func Audience(hostPub []byte) string { return "apple-device-tunnel:" + Fingerprint(hostPub) }
