// Package usbmux is a filtering proxy for Apple's usbmuxd protocol (plist version).
//
// A remote client talks to it exactly as it would to /var/run/usbmuxd, so libimobiledevice,
// pymobiledevice3 (--usbmux) and go-ios (USBMUXD_SOCKET_ADDRESS) work unchanged. The proxy shows
// only the devices the client may use, refuses to save or delete pair records, and after a
// successful Connect becomes a plain byte pipe to the device port.
package usbmux

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"

	"howett.net/plist"
)

const (
	headerLen    = 16
	versionPlist = 1
	typePlist    = 8
	maxMessage   = 4 << 20
)

// Message is one usbmuxd packet.
type Message struct {
	Version uint32
	Type    uint32
	Tag     uint32
	Body    map[string]any
}

// Read reads one packet.
func Read(r io.Reader) (Message, error) {
	var h [headerLen]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		return Message{}, err
	}
	n := binary.LittleEndian.Uint32(h[0:])
	m := Message{
		Version: binary.LittleEndian.Uint32(h[4:]),
		Type:    binary.LittleEndian.Uint32(h[8:]),
		Tag:     binary.LittleEndian.Uint32(h[12:]),
	}
	if n < headerLen || n > maxMessage {
		return m, fmt.Errorf("usbmux packet length %d out of range", n)
	}
	body := make([]byte, n-headerLen)
	if _, err := io.ReadFull(r, body); err != nil {
		return m, err
	}
	if m.Version != versionPlist || m.Type != typePlist {
		return m, fmt.Errorf("only the plist usbmux protocol is supported (got version %d type %d)", m.Version, m.Type)
	}
	if _, err := plist.Unmarshal(body, &m.Body); err != nil {
		return m, fmt.Errorf("bad usbmux plist: %w", err)
	}
	return m, nil
}

// Write writes one packet as an XML plist.
func Write(w io.Writer, m Message) error {
	body, err := plist.Marshal(m.Body, plist.XMLFormat)
	if err != nil {
		return err
	}
	var buf bytes.Buffer
	var h [headerLen]byte
	binary.LittleEndian.PutUint32(h[0:], uint32(headerLen+len(body)))
	binary.LittleEndian.PutUint32(h[4:], versionPlist)
	binary.LittleEndian.PutUint32(h[8:], typePlist)
	binary.LittleEndian.PutUint32(h[12:], m.Tag)
	buf.Write(h[:])
	buf.Write(body)
	_, err = w.Write(buf.Bytes())
	return err
}

// Result codes used by usbmuxd.
const (
	ResultOK          = 0
	ResultBadCommand  = 1
	ResultBadDevice   = 2
	ResultConnRefused = 3
)

func result(tag uint32, n int) Message {
	return Message{Version: versionPlist, Type: typePlist, Tag: tag, Body: map[string]any{"MessageType": "Result", "Number": n}}
}

// Policy decides which devices a client sees, by usbmux serial number (the device's UDID).
type Policy struct {
	AllowSerial   func(serial string) bool
	AllowPairRead bool // lockdown needs the pair record; reading it hands over the device's trust
}

func toInt(v any) (int64, bool) {
	switch x := v.(type) {
	case uint64:
		return int64(x), true
	case int64:
		return x, true
	case int:
		return int64(x), true
	case uint32:
		return int64(x), true
	case int32:
		return int64(x), true
	case float64:
		return int64(x), true
	}
	return 0, false
}

func serialOf(entry map[string]any) string {
	if p, ok := entry["Properties"].(map[string]any); ok {
		if s, ok := p["SerialNumber"].(string); ok {
			return s
		}
	}
	return ""
}

// Proxy serves one client connection: client is the remote side, dial opens usbmuxd.
func Proxy(client io.ReadWriteCloser, dial func() (net.Conn, error), pol Policy) error {
	defer client.Close()
	up, err := dial()
	if err != nil {
		return fmt.Errorf("usbmuxd: %w", err)
	}
	defer up.Close()
	allowedIDs := map[int64]bool{}

	// lookup refreshes the DeviceID → allowed map from a separate ListDevices.
	lookup := func(id int64) bool {
		if allowedIDs[id] {
			return true
		}
		c, err := dial()
		if err != nil {
			return false
		}
		defer c.Close()
		if err := Write(c, Message{Tag: 1, Body: map[string]any{"MessageType": "ListDevices", "ProgName": "apple-device-tunnel", "ClientVersionString": "apple-device-tunnel"}}); err != nil {
			return false
		}
		m, err := Read(c)
		if err != nil {
			return false
		}
		list, _ := m.Body["DeviceList"].([]any)
		for _, e := range list {
			entry, _ := e.(map[string]any)
			did, _ := toInt(entry["DeviceID"])
			if pol.AllowSerial(serialOf(entry)) {
				allowedIDs[did] = true
			}
		}
		return allowedIDs[id]
	}

	for {
		req, err := Read(client)
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		}
		mt, _ := req.Body["MessageType"].(string)
		switch mt {
		case "ListDevices", "ReadBUID", "ListListeners":
			if err := Write(up, req); err != nil {
				return err
			}
			resp, err := Read(up)
			if err != nil {
				return err
			}
			if mt == "ListDevices" {
				list, _ := resp.Body["DeviceList"].([]any)
				kept := []any{}
				for _, e := range list {
					entry, _ := e.(map[string]any)
					if pol.AllowSerial(serialOf(entry)) {
						did, _ := toInt(entry["DeviceID"])
						allowedIDs[did] = true
						kept = append(kept, entry)
					}
				}
				resp.Body["DeviceList"] = kept
			}
			if mt == "ListListeners" {
				resp.Body["ListenerList"] = []any{}
			}
			if err := Write(client, resp); err != nil {
				return err
			}
		case "ReadPairRecord":
			id, _ := req.Body["PairRecordID"].(string)
			if !pol.AllowPairRead || !pol.AllowSerial(id) {
				if err := Write(client, result(req.Tag, ResultBadDevice)); err != nil {
					return err
				}
				continue
			}
			if err := Write(up, req); err != nil {
				return err
			}
			resp, err := Read(up)
			if err != nil {
				return err
			}
			if err := Write(client, resp); err != nil {
				return err
			}
		case "Connect":
			id, _ := toInt(req.Body["DeviceID"])
			if !lookup(id) {
				return Write(client, result(req.Tag, ResultBadDevice))
			}
			if err := Write(up, req); err != nil {
				return err
			}
			resp, err := Read(up)
			if err != nil {
				return err
			}
			if err := Write(client, resp); err != nil {
				return err
			}
			if n, _ := toInt(resp.Body["Number"]); n != ResultOK {
				return nil
			}
			pipe(client, up)
			return nil
		case "Listen":
			if err := Write(up, req); err != nil {
				return err
			}
			resp, err := Read(up)
			if err != nil {
				return err
			}
			if err := Write(client, resp); err != nil {
				return err
			}
			if n, _ := toInt(resp.Body["Number"]); n != ResultOK {
				continue
			}
			// From here usbmuxd only sends events.
			go func() { _, _ = io.Copy(io.Discard, client); up.Close() }()
			for {
				ev, err := Read(up)
				if err != nil {
					return nil
				}
				did, _ := toInt(ev.Body["DeviceID"])
				switch ev.Body["MessageType"] {
				case "Attached":
					if !pol.AllowSerial(serialOf(ev.Body)) {
						continue
					}
					allowedIDs[did] = true
				default: // Detached, Paired
					if !allowedIDs[did] {
						continue
					}
				}
				if err := Write(client, ev); err != nil {
					return err
				}
			}
		default:
			// SavePairRecord, DeletePairRecord and anything unknown stay on the host.
			if err := Write(client, result(req.Tag, ResultBadCommand)); err != nil {
				return err
			}
		}
	}
}

func pipe(a io.ReadWriter, b io.ReadWriter) {
	done := make(chan struct{}, 2)
	go func() { _, _ = io.Copy(a, b); done <- struct{}{} }()
	go func() { _, _ = io.Copy(b, a); done <- struct{}{} }()
	<-done
}
