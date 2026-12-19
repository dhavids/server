# vps

Bootstraps the VPS that runs the DERP relay and the shared `cloudflared`
tunnel. Run first, before `derp/` or `cloudflared/`.

## Scripts, run in order

| # | Script | Runs on |
|---|---|---|
| 1 | `setup-ssh.sh` | VPS, as `root` |
| 2 | `setup.sh` | VPS, as the admin account |
| 3 | `derp/setup.sh -a` | VPS, as the admin account |
| 4 | `update.sh` | VPS, called by `guac/setup.sh -a` |
| 5 | `provision-host.sh` | VPS, called by `guac/add-host.sh` |
| 6 | `deprovision-host.sh` | VPS, called by `guac/remove-host.sh` |

On a fresh box, update and reboot first:

```
sudo apt update && sudo apt upgrade -y && sudo reboot
```

Skipping this can make `openssh-server` fail its postinstall restart (a
known Debian/Ubuntu race when systemd or the kernel upgrade in the same
transaction). If `sudo systemctl daemon-reload && sudo dpkg --configure -a`
doesn't fix it, retry from the provider's console rather than over SSH.

### 1. `setup-ssh.sh`: once, as `root`

```
sudo bash setup-ssh.sh -g <github-user> -i <key-id-chars> -e <you@example.com>
```

Creates the admin account, authorizes your key (`-k` for a key or file,
or `-g` to fetch it from GitHub) and hardens SSH. When it finishes,
reconnect as the account it names.

### 2. `setup.sh`: as the admin account

```
sudo bash setup.sh -d example.com -e you@example.com
```

Joins the tailnet (one-time browser approval), then runs
`derp/setup.sh --prepare`.

### 3. `derp/setup.sh -a`: once DNS points at this VPS

```
sudo bash ../derp/setup.sh -a
```

Runs derp's activate phase (DNS checks and the certificate).

### 4–6. Called by `guac/`

`update.sh`, `provision-host.sh` and `deprovision-host.sh` are run over
SSH by the matching `guac/` scripts, not by hand. They publish the
Guacamole subdomain through the shared tunnel and add or remove a
client's tunnel access. See `guac/README.md`.
