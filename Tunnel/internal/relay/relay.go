// Package relay is an optional meeting point for a host and its clients when neither can reach
// the other directly. It only pipes bytes: sessions are end-to-end encrypted to the host key, so
// the relay can't read or change them, and a fake host can't complete a handshake.
//
//	host:   GET /v1/host/{hostID}            control WebSocket; relay sends "accept {session}"
//	host:   GET /v1/accept/{hostID}/{session} data WebSocket for one client
//	client: GET /v1/connect/{hostID}          data WebSocket, paired with the host's accept
//
// hostID is the host key's fingerprint. A relay token (RELAY_TOKEN) can be required from hosts
// so strangers can't park on the relay.
package relay

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"io"
	"log"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
)

// Relay pairs host and client WebSockets.
type Relay struct {
	HostToken string // required in "Authorization: Bearer" from hosts when set
	Log       *log.Logger

	mu      sync.Mutex
	hosts   map[string]*websocket.Conn
	waiting map[string]chan net.Conn
}

func (r *Relay) init() {
	if r.hosts == nil {
		r.hosts = map[string]*websocket.Conn{}
		r.waiting = map[string]chan net.Conn{}
	}
}

func accept(w http.ResponseWriter, req *http.Request) (*websocket.Conn, bool) {
	ws, err := websocket.Accept(w, req, &websocket.AcceptOptions{InsecureSkipVerify: true})
	if err != nil {
		return nil, false
	}
	ws.SetReadLimit(1 << 20)
	return ws, true
}

func (r *Relay) hostAllowed(req *http.Request) bool {
	if r.HostToken == "" {
		return true
	}
	got := strings.TrimPrefix(req.Header.Get("Authorization"), "Bearer ")
	return subtle.ConstantTimeCompare([]byte(got), []byte(r.HostToken)) == 1
}

// Handler serves the relay endpoints.
func (r *Relay) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) { _, _ = io.WriteString(w, "ok\n") })
	mux.HandleFunc("/v1/host/{id}", func(w http.ResponseWriter, req *http.Request) {
		if !r.hostAllowed(req) {
			http.Error(w, "relay token required", http.StatusUnauthorized)
			return
		}
		id := req.PathValue("id")
		ws, ok := accept(w, req)
		if !ok {
			return
		}
		r.mu.Lock()
		r.init()
		if old := r.hosts[id]; old != nil {
			_ = old.Close(websocket.StatusGoingAway, "replaced")
		}
		r.hosts[id] = ws
		r.mu.Unlock()
		r.Log.Printf("host %s connected", id)
		// Keep reading so pings and closes are handled.
		for {
			if _, _, err := ws.Read(context.Background()); err != nil {
				break
			}
		}
		r.mu.Lock()
		if r.hosts[id] == ws {
			delete(r.hosts, id)
		}
		r.mu.Unlock()
		r.Log.Printf("host %s gone", id)
	})
	mux.HandleFunc("/v1/accept/{id}/{session}", func(w http.ResponseWriter, req *http.Request) {
		if !r.hostAllowed(req) {
			http.Error(w, "relay token required", http.StatusUnauthorized)
			return
		}
		key := req.PathValue("id") + "/" + req.PathValue("session")
		r.mu.Lock()
		r.init()
		ch := r.waiting[key]
		delete(r.waiting, key)
		r.mu.Unlock()
		if ch == nil {
			http.Error(w, "no such session", http.StatusNotFound)
			return
		}
		ws, ok := accept(w, req)
		if !ok {
			return
		}
		ctx, cancel := context.WithCancel(context.Background())
		nc := &closeNotify{Conn: websocket.NetConn(ctx, ws, websocket.MessageBinary), done: make(chan struct{})}
		ch <- nc
		<-nc.done
		cancel()
	})
	mux.HandleFunc("/v1/connect/{id}", func(w http.ResponseWriter, req *http.Request) {
		id := req.PathValue("id")
		r.mu.Lock()
		r.init()
		host := r.hosts[id]
		var sid [16]byte
		_, _ = rand.Read(sid[:])
		session := hex.EncodeToString(sid[:])
		ch := make(chan net.Conn, 1)
		if host != nil {
			r.waiting[id+"/"+session] = ch
		}
		r.mu.Unlock()
		if host == nil {
			http.Error(w, "host is not connected to this relay", http.StatusServiceUnavailable)
			return
		}
		ws, ok := accept(w, req)
		if !ok {
			return
		}
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		_ = host.Write(ctx, websocket.MessageText, []byte("accept "+session))
		var hostConn net.Conn
		select {
		case hostConn = <-ch:
		case <-time.After(20 * time.Second):
			r.mu.Lock()
			delete(r.waiting, id+"/"+session)
			r.mu.Unlock()
			_ = ws.Close(websocket.StatusTryAgainLater, "host did not answer")
			return
		}
		client := websocket.NetConn(ctx, ws, websocket.MessageBinary)
		done := make(chan struct{}, 2)
		go func() { _, _ = io.Copy(hostConn, client); done <- struct{}{} }()
		go func() { _, _ = io.Copy(client, hostConn); done <- struct{}{} }()
		<-done
		_ = hostConn.Close()
		_ = client.Close()
	})
	return mux
}

type closeNotify struct {
	net.Conn
	once sync.Once
	done chan struct{}
}

func (c *closeNotify) Close() error {
	c.once.Do(func() { close(c.done) })
	return c.Conn.Close()
}
