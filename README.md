# server

Shell scripts for running a small self-hosted remote-access stack on
Ubuntu/Debian machines:

- **`derp/`**: a custom Tailscale DERP relay
- **`cloudflared/`**: one shared Cloudflare Tunnel in front of the services
- **`guac/`**: Apache Guacamole for browser-based VNC/RDP into other machines
- **`vps/`, `utils/`**: SSH bootstrap, hardening and shared helpers

The VPS is the one machine that needs a public IP; everything else reaches
it over Tailscale or the tunnel. Everything runs natively under systemd
except Guacamole, which uses Docker Compose.

## Setting up a VPS

**1. `vps/setup-ssh.sh`**: once, as `root` on a fresh VPS:

```
sudo bash vps/setup-ssh.sh -g <github-user> -i <key-id-chars> -e <you@example.com>
```

Creates an admin account, authorizes your key and hardens SSH. When it
finishes, reconnect as the account it names.

**2. `vps/setup.sh`**: as that account:

```
sudo bash vps/setup.sh -d example.com -e you@example.com
```

Joins Tailscale, then runs `derp/setup.sh --prepare`: installs derper,
brings the shared `cloudflared` tunnel up, and prints a `derpMap` block.
Add that block to your tailnet policy file by hand (Tailscale admin
console, Access controls), or the tailnet won't use the relay.

**3. `derp/setup.sh -a`**: once `derp.<domain>` points directly at the
VPS and your provider's firewall allows 80/tcp and 3478/udp:

```
sudo bash derp/setup.sh -a
```

Gets the real certificate, restarts derper, switches the `derp.<domain>`
DNS record over to the Cloudflare tunnel, and checks derper is live.

## SSH over Tailscale on any machine

Installs Tailscale and joins the tailnet if needed, turns on its
auto-update, and adds SSH access over the tailnet. The rest of the
machine's SSH setup is left alone.

```bash
sudo bash utils/sh/tailscale-ssh.sh --check   # report only; prints the ssh line
sudo bash utils/sh/tailscale-ssh.sh           # apply, prompting before each change
```

`--nopasswd` also lets your account use sudo without a password.

By default it enables Tailscale SSH, so logins are authorised by your
tailnet's SSH policy and no key is needed on the machine; the policy must
have an `ssh` rule covering it. `--pub_key_only` uses the machine's own
SSH server over the tailnet instead, and turns off password login if it
is still on; give it your key with `-k <.pub file or key line>` or
`-g <github-user> -i <last-chars>` (checked, fingerprint shown first).

Both modes end by printing the `ssh` command to use. See `--help` for
options.

On Windows, use `utils/ps/tailscale-ssh.ps1` instead: see
[`utils/ps/README.md`](utils/ps/README.md), which also covers installing
git with winget. [`utils/README.md`](utils/README.md) lists which script
to use on which system.

## Layout

- **`vps/`**: VPS bootstrap and host provisioning
- **`derp/`**: the DERP relay
- **`cloudflared/`**: the shared tunnel and its ingress config
- **`guac/`**: the Guacamole stack and the client-side tunnel script
- **`wcp/`**: deploy script for the wcp file server
- **`utils/`**: shared shell helpers (`sh/`), requirement definitions
  (`conf/`) and Windows PowerShell scripts (`ps/`)

`vps/`, `guac/` and `utils/` have their own READMEs with details.
