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
- **Only clients your Mac lists get in**, by one of two proofs:
  - a client key (`keygen` on the sandbox, `host allow-key` on the Mac), or
  - a GitHub Actions job's OIDC token, checked against GitHub's keys. The token's audience is tied to
    this host key, so a token made for anything else is refused. Rules match repository (and
    optionally its numeric id), refs, events, workflow and environment. `pull_request_target` and
    `workflow_run` are refused unless a rule lists them; GitHub gives no OIDC token to pull requests
    from forks. No secret is stored in the repository.
- **Each client is limited** to named services, devices and (for `tcp`) ports. Edits to
  `host.json` apply to new sessions at once; `host revoke NAME` removes a client.
- Pair records are never saved or deleted through the tunnel; device events and lists only show
  the client's devices.

## Mac (host)

Config and keys live in `~/Library/Application Support/apple-device-mcp/tunnel` (`host.json`,
`host.key`, `logs/`). The host listens on `127.0.0.1:7461` only, until you choose a front door.

```sh
apple-device-tunnel host init --name "Pedro's Mac"         # prints the host key (public)
apple-device-tunnel host allow-github actions 0rg4n1z4t10n/apple-device-mcp --ref refs/heads/master
apple-device-tunnel host allow-key sandbox adtpub1:...      # from `keygen` on the sandbox
apple-device-tunnel host install-agent                     # runs `host serve` at login
```

Rule flags: `--services mcp,devices,usbmux,tcp` (default `mcp,devices`), `--devices "Pedro's
iPhone,Living Room"` (default `*`), `--ports 8100,9100`.

### Front door (how remote machines reach the Mac)

Pick one; the tunnel is encrypted end to end either way.

1. **Cloudflare Tunnel** (`cloudflared`, Cloudflare's own PKG): a named tunnel on a hostname of
   yours, `cloudflared tunnel run` pointing at `http://127.0.0.1:7461`. Needs a Cloudflare account
   and a domain on it. A quick tunnel (`cloudflared tunnel --url http://127.0.0.1:7461`) needs no
   account but gets a new trycloudflare.com address on each start.
2. **Tailscale Funnel**: `tailscale funnel 7461`; a stable `*.ts.net` address, Tailscale account.
3. **The built-in relay** on any small server: `apple-device-tunnel relay --host-token T`, and on
   the Mac `host serve --relay wss://relay.example --relay-token T`. Clients use
   `wss://relay.example/v1/connect/HOSTID`.
4. **Direct**: `--listen 0.0.0.0:7461` behind a port forward (plain ws; still end-to-end encrypted).

## Remote machine (client)

```sh
export APPLE_DEVICE_TUNNEL_URL=wss://devices.example.com/v1/tunnel
export APPLE_DEVICE_TUNNEL_HOST_KEY=adtpub1:...
export APPLE_DEVICE_TUNNEL_KEY_FILE="$XDG_DATA_HOME/apple-device-mcp/tunnel/client.key"
apple-device-tunnel keygen --out "$APPLE_DEVICE_TUNNEL_KEY_FILE"   # once; give the printed key to the host
apple-device-tunnel devices
claude mcp add apple-devices -- apple-device-tunnel mcp
apple-device-tunnel usbmux --listen unix:/tmp/usbmuxd.sock &        # if allowed
apple-device-tunnel forward -L 8100:"Pedro's iPhone":8100 &          # if allowed
```

### GitHub Actions

```yaml
permissions: { contents: read, id-token: write }
concurrency: { group: real-devices, cancel-in-progress: false }   # one job at a time on the devices
steps:
  - uses: actions/checkout@v4
  - uses: ./Tunnel
    with: { url: "${{ vars.TUNNEL_URL }}", host-key: "${{ vars.TUNNEL_HOST_KEY }}" }
  - run: python3 Tunnel/scripts/real_device_smoke.py
```

See `examples/real-devices.yml`. Both values are public, so they are repository variables, not
secrets. Linux runners are enough: the devices stay on the Mac.

## Development

```sh
go test ./...                  # host, clients, stand-in GitHub OIDC issuer, usbmuxd, devicectl and relay
scripts/build.sh 0.0.1 dist    # universal macOS binary (lipo on macOS) and Linux tarballs
```
