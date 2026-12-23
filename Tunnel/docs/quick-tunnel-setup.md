# Turning on the Cloudflare quick tunnel

What happens on the Mac, and what each remote machine needs. Step 1 can be done before the PKG
ships the tunnel; the rest need `apple-device-tunnel` installed (apple-device-mcp 0.0.11 or later).

## On the Mac

1. **Install cloudflared** with Cloudflare's own PKG: `cloudflared-arm64.pkg` from
   https://github.com/cloudflare/cloudflared/releases (2026.12.2 is the latest). It installs
   `/usr/local/bin/cloudflared`. No Cloudflare account and no `cloudflared login`.
2. **Set up the host:**

   ```sh
   apple-device-tunnel host init --name "Pedro's Mac"   # prints the host key; it is public
   apple-device-tunnel host front-door cloudflare-quick
   apple-device-tunnel host install-agent                # runs at login, restarts itself
   apple-device-tunnel host status                       # shows the trycloudflare.com address
   ```

   Everything is kept in `~/Library/Application Support/apple-device-mcp/tunnel/`: `host.key`,
   `host.json`, `front-door.json`, `public-url` (only the current address), `logs/host.log`.
   `host uninstall-agent` turns it all off.
3. **The address changes** every time the quick tunnel starts (a restart, a reboot, a network
   change). Read it from `host status` or `public-url`, or add `--on-change /path/to/your-script`
   to step 2 to run a script of yours with `APPLE_DEVICE_TUNNEL_PUBLIC_URL` set whenever it changes.
4. **Allow each remote machine**: it runs `apple-device-tunnel keygen --out FILE` and shows you
   the `adtpub1:...` line; you run `apple-device-tunnel host allow-key NAME adtpub1:...`
   (optionally `--devices "Pedro's iPhone"`, `--services mcp,devices,usbmux,tcp`).
   `host revoke NAME` takes it away.
5. The Mac must be awake and you logged in for the devices to be reachable.

## On a remote machine

```sh
export APPLE_DEVICE_TUNNEL_URL=https://NAME.trycloudflare.com   # from host status
export APPLE_DEVICE_TUNNEL_HOST_KEY=adtpub1:...                 # from host init
export APPLE_DEVICE_TUNNEL_KEY_FILE=/path/to/client.key         # from keygen
apple-device-tunnel devices
claude mcp add apple-devices -- apple-device-tunnel mcp
```

For Claude's cloud sandbox this also needs network access for `*.trycloudflare.com`: the name
changes on each start, so the whole domain is needed, which also lets the sandbox reach anyone
else's quick tunnels (a named tunnel needs only one hostname). Untested so far: whether the
sandbox's network proxy passes WebSockets to trycloudflare.com.
