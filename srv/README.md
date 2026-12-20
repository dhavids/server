# srv

Sets up a self-contained guac box. Guacamole (`guacd`, the webapp and
Postgres) runs in Docker behind a small Caddy front. The front serves a
page at `/` that links to each service, and each service under its own
path: guac is at `/guacamole/`.

The front is reachable two ways:

- **Public:** through the box's own cloudflared tunnel, at `PUBLIC_HOST`.
- **Tailnet only:** through Tailscale Serve, at `https://<box>.<tailnet>.ts.net/`.

Everything starts at boot. Each box runs its own tunnel, so two boxes
never share one.

## Setup

1. Join the tailnet and set up SSH. From the repo root:

   ```
   sudo bash utils/sh/tailscale-ssh.sh
   ```

2. Fill in this box's names:

   ```
   cp srv/.env.example srv/.env
   ```

   Then edit `srv/.env`. It is never committed.

3. Run the setup:

   ```
   sudo bash srv/setup.sh
   ```

   The first run prints a Cloudflare login URL. Open it, pick the domain,
   and the run carries on.

4. Open `/guacamole/` and log in as `guacadmin` / `guacadmin`. Create your
   own admin user, log in as it, and change or delete `guacadmin`.

`--list-steps` shows the steps. `--only`, `--skip` and `--start` run part
of them, for example `--skip tunnel` to bring guac up on the tailnet only.

## Adding a service

Under a path on the box's names: add `srv.caddy` to the service's folder,
for example:

```
# link: /notes/ Notes
handle /notes* {
	reverse_proxy 127.0.0.1:9000
}
```

The `# link:` line adds it to the page at `/`. Then run
`sudo bash srv/setup.sh --only front`. The service must work under that
path prefix.

On its own hostname: add a `cloudflared.ingress.<name>.yml` fragment to
the service's folder, then run:

```
sudo bash cloudflared/reconfigure.sh
sudo cloudflared tunnel route dns <tunnel-name> <its-hostname>
```

Neither way touches guac's files.

## Adding a device

On the device, clone this repo and run:

```
bash guac/client.sh --share --mode tailnet
```

It turns on the device's remote-desktop server and prints the command to
run here, on the guac box. Copy that command and run it from the repo
root. Re-running either side is safe.

`--mode` picks how guac reaches the device:

| Mode | Device needs | How guac reaches it |
|---|---|---|
| `tailnet` | Tailscale | Straight to its tailnet IP, found by its exact name |
| `self-host` | `autossh` | Through a relay VPS it keeps a tunnel to |
| `cloudflare` | `autossh`, `cloudflared` | Not built yet |

`self-host` needs `VPS_HOST` (the relay's full tailnet name) and
`VPS_PUBLIC_HOST` set in `srv/.env`.

To remove a device, run `sudo bash guac/remove-host.sh --mode <mode> --name
<name>` here.

The device's server:

- GNOME on Wayland: GNOME Remote Desktop (RDP), sharing the desktop on
  screen. No sudo needed. If the screen asks to unlock the keyring, do so.
- Xorg: `x11vnc` (VNC), sharing the desktop on screen.
- Anything already listening on 3389 or 5900 is reused.

The RDP login is kept in `~/.ssh/guac_rdp_password` on the device.
