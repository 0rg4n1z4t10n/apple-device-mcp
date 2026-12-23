# Turning on the Cloudflare quick tunnel

What happens on the Mac, what changes in the repository, and what the cloud sandbox needs. Steps
1 and 2 can be done before the PKG ships the tunnel; the rest need `apple-device-tunnel` installed.

## On the Mac

1. **Install cloudflared** with Cloudflare's own PKG: `cloudflared-arm64.pkg` from
   https://github.com/cloudflare/cloudflared/releases (2026.12.2 is the latest). It installs
   `/usr/local/bin/cloudflared`. No Cloudflare account and no `cloudflared login`.
2. **Make a fine-grained GitHub token** (github.com > Settings > Developer settings >
   Fine-grained tokens > Generate new token):
   - Resource owner: `0rg4n1z4t10n` (the organization may need to approve it).
   - Repository access: only `0rg4n1z4t10n/apple-device-mcp`.
   - Repository permissions: **Variables: Read and write**. Nothing else.
   - Expiry: your choice; when it runs out the Mac logs that it can't update the address.
   It only lets the Mac rewrite this repository's Actions variables; it can't read code, secrets
   or push.
3. **Set up the host** (after installing the PKG):

   ```sh
   apple-device-tunnel host init --name "Pedro's Mac"          # prints the host key; it is public
   pbpaste | apple-device-tunnel host save-secret github-token  # with the token on the clipboard
   apple-device-tunnel host allow-github actions 0rg4n1z4t10n/apple-device-mcp \
       --ref refs/heads/master --ref 'refs/heads/claude/**'
   apple-device-tunnel host front-door cloudflare-quick \
       --publish-github-variable 0rg4n1z4t10n/apple-device-mcp/TUNNEL_URL
   apple-device-tunnel host install-agent                       # runs at login, restarts itself
   apple-device-tunnel host status                              # shows the trycloudflare.com address
   ```

   Everything is kept in `~/Library/Application Support/apple-device-mcp/tunnel/`: `host.key`,
   `host.json`, `github-token` (readable only by you), `front-door.json`, `logs/host.log`.
   `host uninstall-agent` turns it all off; `host revoke actions` removes the Actions rule.
4. The Mac must be awake and you logged in for the devices to be reachable.

## In the repository

- `TUNNEL_URL` (variable): the Mac creates and updates it itself with the token above, each time
  the quick tunnel gets a new address.
- `TUNNEL_HOST_KEY` (variable): the `adtpub1:...` key that `host init` printed. Public; it pins
  your Mac so a stranger's quick tunnel can't pose as it.
- A workflow like `Tunnel/examples/real-devices.yml` (`permissions: id-token: write`,
  `concurrency: real-devices`). Jobs only get in from `master` and `claude/...` branches of this
  repository; pull requests from forks never get the token they'd need.

## For Claude's cloud sandbox

- Network access for `*.trycloudflare.com`. The name changes on each start, so the whole domain
  is needed; that also lets the sandbox reach anyone else's quick tunnels, which is the price of
  having no account (a named tunnel needs only one hostname).
- A client key: the sandbox runs `apple-device-tunnel keygen`, and you allow it once with
  `apple-device-tunnel host allow-key sandbox adtpub1:...`. The sandbox finds the current address
  with `github-variable:0rg4n1z4t10n/apple-device-mcp/TUNNEL_URL`.
- Untested: whether the sandbox's network proxy passes WebSockets to trycloudflare.com.
