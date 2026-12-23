// Package wire is the tunnel's secure session: a Noise IK handshake (X25519, ChaCha20-Poly1305,
// SHA-256) over any byte stream (a WebSocket, a relay pipe, TCP), then yamux streams inside it.
//
// The client always knows the host's static public key in advance (it is pinned), so nobody in the
// middle (a relay, Cloudflare, an HTTPS proxy that re-terminates TLS) can read or change traffic.
// The client's first handshake message carries its credentials, encrypted to the host key.
package wire

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"time"

	"github.com/flynn/noise"
	"github.com/hashicorp/yamux"

	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/keys"
)

// Prologue binds the handshake to this protocol and version.
var Prologue = []byte("apple-device-tunnel/1")

var suite = noise.NewCipherSuite(noise.DH25519, noise.CipherChaChaPoly, noise.HashSHA256)

const maxFrame = 65535
const maxPlain = maxFrame - 16

// Hello is the client's first-message payload.
type Hello struct {
	V      int    `json:"v"`
	Auth   string `json:"auth"`            // "key" or "github"
	Token  string `json:"token,omitempty"` // GitHub Actions OIDC token for "github"
	Client string `json:"client,omitempty"`
}

// Welcome is the host's reply payload.
type Welcome struct {
	OK       bool     `json:"ok"`
	Error    string   `json:"error,omitempty"`
	Host     string   `json:"host,omitempty"`
	Name     string   `json:"name,omitempty"`
	Services []string `json:"services,omitempty"`
}

// Authorizer decides whether a client may in, from its static key and hello.
// It returns the client's name and services, or an error that is sent back to the client.
type Authorizer func(clientStatic []byte, hello Hello) (name string, services []string, err error)

func writeFrame(w io.Writer, b []byte) error {
	if len(b) > maxFrame {
		return errors.New("frame too large")
	}
	buf := make([]byte, 2+len(b))
	binary.BigEndian.PutUint16(buf, uint16(len(b)))
	copy(buf[2:], b)
	_, err := w.Write(buf)
	return err
}

func readFrame(r io.Reader) ([]byte, error) {
	var h [2]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		return nil, err
	}
	b := make([]byte, binary.BigEndian.Uint16(h[:]))
	_, err := io.ReadFull(r, b)
	return b, err
}

// secureConn is a net.Conn whose bytes travel as Noise transport messages.
type secureConn struct {
	raw     net.Conn
	enc     *noise.CipherState
	dec     *noise.CipherState
	wmu     sync.Mutex
	rmu     sync.Mutex
	pending []byte
}

func (c *secureConn) Write(p []byte) (int, error) {
	c.wmu.Lock()
	defer c.wmu.Unlock()
	n := 0
	for len(p) > 0 {
		chunk := p
		if len(chunk) > maxPlain {
			chunk = chunk[:maxPlain]
		}
		ct, err := c.enc.Encrypt(nil, nil, chunk)
		if err != nil {
			return n, err
		}
		if err := writeFrame(c.raw, ct); err != nil {
			return n, err
		}
		n += len(chunk)
		p = p[len(chunk):]
	}
	return n, nil
}

func (c *secureConn) Read(p []byte) (int, error) {
	c.rmu.Lock()
	defer c.rmu.Unlock()
	for len(c.pending) == 0 {
		ct, err := readFrame(c.raw)
		if err != nil {
			return 0, err
		}
		pt, err := c.dec.Decrypt(nil, nil, ct)
		if err != nil {
			return 0, fmt.Errorf("tunnel message failed to decrypt: %w", err)
		}
		c.pending = pt
	}
	n := copy(p, c.pending)
	c.pending = c.pending[n:]
	return n, nil
}

func (c *secureConn) Close() error                       { return c.raw.Close() }
func (c *secureConn) LocalAddr() net.Addr                { return c.raw.LocalAddr() }
func (c *secureConn) RemoteAddr() net.Addr               { return c.raw.RemoteAddr() }
func (c *secureConn) SetDeadline(t time.Time) error      { return c.raw.SetDeadline(t) }
func (c *secureConn) SetReadDeadline(t time.Time) error  { return c.raw.SetReadDeadline(t) }
func (c *secureConn) SetWriteDeadline(t time.Time) error { return c.raw.SetWriteDeadline(t) }

func yamuxConfig() *yamux.Config {
	cfg := yamux.DefaultConfig()
	cfg.KeepAliveInterval = 20 * time.Second
	cfg.ConnectionWriteTimeout = 30 * time.Second
	cfg.MaxStreamWindowSize = 4 << 20
	cfg.LogOutput = io.Discard
	return cfg
}

// Dial runs the client side of the handshake on raw and returns the session.
// static is the client's key (an ephemeral one is fine for GitHub OIDC clients).
func Dial(raw net.Conn, static keys.Pair, hostPub []byte, hello Hello) (*yamux.Session, Welcome, error) {
	hs, err := noise.NewHandshakeState(noise.Config{
		CipherSuite: suite, Pattern: noise.HandshakeIK, Initiator: true,
		Prologue: Prologue, StaticKeypair: static.DHKey(), PeerStatic: hostPub,
	})
	if err != nil {
		return nil, Welcome{}, err
	}
	hello.V = 1
	payload, _ := json.Marshal(hello)
	msg, _, _, err := hs.WriteMessage(nil, payload)
	if err != nil {
		return nil, Welcome{}, err
	}
	_ = raw.SetDeadline(time.Now().Add(30 * time.Second))
	if err := writeFrame(raw, msg); err != nil {
		return nil, Welcome{}, err
	}
	reply, err := readFrame(raw)
	if err != nil {
		return nil, Welcome{}, fmt.Errorf("the host closed the connection during the handshake: %w", err)
	}
	pt, cs1, cs2, err := hs.ReadMessage(nil, reply)
	if err != nil {
		return nil, Welcome{}, fmt.Errorf("the host's reply failed to decrypt (wrong host key?): %w", err)
	}
	_ = raw.SetDeadline(time.Time{})
	var w Welcome
	if err := json.Unmarshal(pt, &w); err != nil {
		return nil, Welcome{}, err
	}
	if !w.OK {
		return nil, w, fmt.Errorf("the host refused this client: %s", w.Error)
	}
	sess, err := yamux.Client(&secureConn{raw: raw, enc: cs1, dec: cs2}, yamuxConfig())
	return sess, w, err
}

// ErrRefused wraps an authorization failure already reported to the client.
var ErrRefused = errors.New("client refused")

// Accept runs the host side of the handshake and returns the session and client name.
func Accept(raw net.Conn, static keys.Pair, hostName string, authorize Authorizer) (*yamux.Session, string, []string, error) {
	hs, err := noise.NewHandshakeState(noise.Config{
		CipherSuite: suite, Pattern: noise.HandshakeIK, Initiator: false,
		Prologue: Prologue, StaticKeypair: static.DHKey(),
	})
	if err != nil {
		return nil, "", nil, err
	}
	_ = raw.SetDeadline(time.Now().Add(30 * time.Second))
	first, err := readFrame(raw)
	if err != nil {
		return nil, "", nil, err
	}
	pt, _, _, err := hs.ReadMessage(nil, first)
	if err != nil {
		return nil, "", nil, fmt.Errorf("handshake failed (client pinned another host key?): %w", err)
	}
	var hello Hello
	w := Welcome{Host: hostName}
	var name string
	var services []string
	if err := json.Unmarshal(pt, &hello); err != nil || hello.V != 1 {
		w.Error = "unsupported protocol version"
	} else if name, services, err = authorize(hs.PeerStatic(), hello); err != nil {
		w.Error = err.Error()
	} else {
		w.OK, w.Name, w.Services = true, name, services
	}
	payload, _ := json.Marshal(w)
	msg, cs1, cs2, err := hs.WriteMessage(nil, payload)
	if err != nil {
		return nil, "", nil, err
	}
	if err := writeFrame(raw, msg); err != nil {
		return nil, "", nil, err
	}
	if !w.OK {
		return nil, "", nil, fmt.Errorf("%w: %s", ErrRefused, w.Error)
	}
	_ = raw.SetDeadline(time.Time{})
	sess, err := yamux.Server(&secureConn{raw: raw, enc: cs2, dec: cs1}, yamuxConfig())
	return sess, name, services, err
}

// Request opens a stream on the host.
type Request struct {
	Service string `json:"service"`          // mcp, usbmux, tcp, devices
	Device  string `json:"device,omitempty"` // tcp: name, identifier or UDID
	Port    int    `json:"port,omitempty"`   // tcp: device port
	Via     string `json:"via,omitempty"`    // tcp: "tunnel" (CoreDevice), "lan", or "" for either
}

// Response is the host's first line on a stream.
type Response struct {
	OK      bool            `json:"ok"`
	Error   string          `json:"error,omitempty"`
	Devices json.RawMessage `json:"devices,omitempty"`
}

// WriteJSONLine writes v as one JSON line.
func WriteJSONLine(w io.Writer, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	_, err = w.Write(append(b, '\n'))
	return err
}

// ReadJSONLine reads one JSON line byte by byte, so no stream bytes after it are consumed.
func ReadJSONLine(r io.Reader, v any) error {
	var buf []byte
	b := make([]byte, 1)
	for {
		if _, err := io.ReadFull(r, b); err != nil {
			return err
		}
		if b[0] == '\n' {
			break
		}
		buf = append(buf, b[0])
		if len(buf) > 1<<20 {
			return errors.New("header line too long")
		}
	}
	return json.Unmarshal(buf, v)
}

// Pipe copies both ways until either side ends, then closes both.
func Pipe(a, b io.ReadWriteCloser) {
	done := make(chan struct{}, 2)
	cp := func(dst io.WriteCloser, src io.Reader) {
		_, _ = io.Copy(dst, src)
		if cw, ok := dst.(interface{ CloseWrite() error }); ok {
			_ = cw.CloseWrite()
		}
		done <- struct{}{}
	}
	go cp(a, b)
	go cp(b, a)
	<-done
	// Give the other direction time to finish after a half close.
	t := time.NewTimer(30 * time.Second)
	select {
	case <-done:
	case <-t.C:
	}
	t.Stop()
	_ = a.Close()
	_ = b.Close()
}
