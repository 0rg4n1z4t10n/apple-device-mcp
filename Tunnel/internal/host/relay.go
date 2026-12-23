package host

import (
	"context"
	"net/http"
	"strings"
	"time"

	"github.com/coder/websocket"

	"github.com/0rg4n1z4t10n/apple-device-mcp/Tunnel/internal/keys"
)

// ServeRelay keeps a control connection to a relay and serves each client the relay hands over.
// base is the relay's wss:// address; token is the relay's host token, if it needs one.
func (s *Server) ServeRelay(ctx context.Context, base, token string) {
	base = strings.TrimRight(base, "/")
	id := keys.Fingerprint(s.Key.Public)
	opts := &websocket.DialOptions{HTTPHeader: http.Header{}}
	if token != "" {
		opts.HTTPHeader.Set("Authorization", "Bearer "+token)
	}
	backoff := time.Second
	for ctx.Err() == nil {
		ws, _, err := websocket.Dial(ctx, base+"/v1/host/"+id, opts)
		if err != nil {
			s.Log.Printf("relay %s: %v (retrying in %s)", base, err, backoff)
			select {
			case <-ctx.Done():
				return
			case <-time.After(backoff):
			}
			if backoff < time.Minute {
				backoff *= 2
			}
			continue
		}
		backoff = time.Second
		s.Log.Printf("relay %s: connected; clients use %s/v1/connect/%s", base, base, id)
		pingCtx, stopPing := context.WithCancel(ctx)
		go func() {
			for {
				select {
				case <-pingCtx.Done():
					return
				case <-time.After(25 * time.Second):
					pc, cancel := context.WithTimeout(pingCtx, 15*time.Second)
					_ = ws.Ping(pc)
					cancel()
				}
			}
		}()
		for {
			_, msg, err := ws.Read(ctx)
			if err != nil {
				break
			}
			session, ok := strings.CutPrefix(string(msg), "accept ")
			if !ok || len(session) != 32 {
				continue
			}
			go func() {
				dc, _, err := websocket.Dial(ctx, base+"/v1/accept/"+id+"/"+session, opts)
				if err != nil {
					s.Log.Printf("relay accept: %v", err)
					return
				}
				dc.SetReadLimit(1 << 20)
				s.ServeConn(websocket.NetConn(context.Background(), dc, websocket.MessageBinary))
			}()
		}
		stopPing()
		_ = ws.CloseNow()
		s.Log.Printf("relay %s: disconnected", base)
	}
}
