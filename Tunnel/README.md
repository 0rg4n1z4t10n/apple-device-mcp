# apple-device-tunnel

Shares the Apple devices paired with your Mac with remote machines, so Claude's cloud sandboxes
and GitHub Actions jobs can test against the real iPhone, iPad and Apple TV. One self-contained
Go binary does every part: `host` on the Mac, the client on Linux or macOS, and an optional `relay`.

## What a remote machine gets

| Service | What the remote side sees | Use it for |
|---|---|---|
| `mcp` | The Mac's `apple-device-mcp`, as a local stdio MCP server | Everything the MCP server does: touches, buttons, screenshots, OCR, apps, Apple TV remote. The best layer: the Mac keeps the CoreDevice tunnels, pairings, Xcode and QuickTime capture |
| `devices` | The devices this client may use (JSON) | Checks before a test |
| `usbmux` | A local usbmuxd socket | libimobiledevice, pymobiledevice3 (`--usbmux`), go-ios (`USBMUXD_SOCKET_ADDRESS`): lockdown services on USB or Wi-Fi-synced devices. It hands over the device's pair record, so it is off unless you give it |
| `tcp` | Local ports that reach a device port | WebDriverAgent (8100, MJPEG 9100), RemoteXPC services inside Xcode's CoreDevice tunnel (the device's tunnel address from devicectl, RSD port 58783), an Apple TV's Companion or AirPlay control port on the LAN |

What does not cross: UDP (AirPlay video and timing, RTP picture streams) and mDNS discovery. Tools
like pyatv still work with the address and port given by hand, and the picture is better taken
through `mcp` (the Mac captures it and sends images).

## Security

- **End-to-end encrypted to your Mac's key.** Noise IK (X25519, ChaCha20-Poly1305) inside a
  WebSocket. Clients pin the host's public key, so a relay, Cloudflare, or an HTTPS proxy that
  re-terminates TLS sees only ciphertext, and a fake host can't finish a handshake.
- **Only clients your Mac lists get in.** Each remote machine has its own key (`keygen` on that
  machine, `host allow-key` on the Mac). This works the same for a cloud sandbox, a CI runner of
  any kind, or another computer.
- Optionally, a GitHub Actions job can use its OIDC token instead of a key (`host allow-github`).
  The token's audience is tied to this host key, and rules match repository (and optionally its
  numeric id), refs, events, workflow and environment; `pull_request_target` and `workflow_run`
  are refused unless a rule lists them. Nothing uses this unless you add such a rule.
- **Each client is limited** to named services, devices and (for `tcp`) ports. Edits to
  `host.json` apply to new sessions at once; `host revoke NAME` removes a client.
- Pair records are never saved or deleted through the tunnel; device events and lists only show
  the client's devices.

## Mac (host)

Config and keys live in `~/Library/Application Support/apple-device-mcp/tunnel` (`host.json`,
`host.key`, `logs/`). The host listens on `127.0.0.1:7461` only, until you choose a front door.

```sh
apple-device-tunnel host init --name "Pedro's Mac"         # prints the host key (public)
apple-device-tunnel host allow-key sandbox adtpub1:...      # from `keygen` on the remote machine
apple-device-tunnel host install-agent                     # runs `host serve` at login
```

Rule flags: `--services mcp,devices,usbmux,tcp` (default `mcp,devices`), `--devices "Pedro's
iPhone,Living Room"` (default `*`), `--ports 8100,9100`.

### Front door (how remote machines reach the Mac)

The host listens on the loopback only; a front door that `host serve` starts and watches gives it a
public address. Sessions stay encrypted end to end, so the front door sees only ciphertext.

| Front door | Address | Needs on the Mac | Set it up |
|---|---|---|---|
| `cloudflare-named` | `https://devices.example.com`, stable | Cloudflare's `cloudflared` PKG; a Cloudflare account with a domain; a tunnel made in the dashboard whose public hostname points at `http://127.0.0.1:7461` | `pbpaste \| apple-device-tunnel host save-secret cloudflare-token`, then `host front-door cloudflare-named --hostname devices.example.com --token` |
| `cloudflare-quick` | `https://RANDOM.trycloudflare.com`, new on every start | `cloudflared` only, no account | `host front-door cloudflare-quick` |
| `tailscale-funnel` | `https://MAC.TAILNET.ts.net`, stable | Tailscale signed in, with Funnel allowed in the tailnet's policy | `host front-door tailscale-funnel` (`--https-port 443\|8443\|10000`) |

The host reports the current address in three ways, and calls nothing else:

- `host status`;
- `tunnel/public-url`, a file holding only the address (empty while the front door is down);
- `--on-change CMD [--on-change ARG]...`, a command of your own that runs with
  `APPLE_DEVICE_TUNNEL_PUBLIC_URL` set each time the address changes (every quick tunnel start),
  for whatever registration you want to set up yourself.

A locally made named tunnel works too: `--tunnel NAME --credentials-file FILE` in place of
`--token`. `host front-door none` turns it off.

Without a front door: the built-in relay on any small server (`apple-device-tunnel relay
--host-token T`, and `host serve --relay wss://relay.example --relay-token T`; clients use
`wss://relay.example/v1/connect/HOSTID`), or `--listen 0.0.0.0:7461` behind a port forward.

## Remote machine (client)

```sh
export APPLE_DEVICE_TUNNEL_URL=https://devices.example.com   # the address `host status` shows
export APPLE_DEVICE_TUNNEL_HOST_KEY=adtpub1:...
export APPLE_DEVICE_TUNNEL_KEY_FILE="$XDG_DATA_HOME/apple-device-mcp/tunnel/client.key"
apple-device-tunnel keygen --out "$APPLE_DEVICE_TUNNEL_KEY_FILE"   # once; give the printed key to the host
apple-device-tunnel devices
claude mcp add apple-devices -- apple-device-tunnel mcp
apple-device-tunnel usbmux --listen unix:/tmp/usbmuxd.sock &        # if allowed
apple-device-tunnel forward -L 8100:"Pedro's iPhone":8100 &          # if allowed
```

### GitHub Actions (optional example)

A job is just another client: give it a key of its own (as a secret) and the public URL and host
key, or have it use its OIDC token if you add an `allow-github` rule. `action.yml` and
`examples/real-devices.yml` show one way; Linux runners are enough, as the devices stay on the Mac.

## Development

```sh
go test ./...                  # host, clients, front doors, stand-in devicectl, usbmuxd, OIDC issuer and relay
scripts/build.sh 0.0.1 dist    # universal macOS binary (lipo on macOS) and Linux tarballs
```

## License

Apache-2.0, see [LICENSE](../LICENSE). Release builds carry the licenses of the Go libraries the
binary is built from in `apple-device-tunnel-THIRD-PARTY.txt`.
