# guac

Runs Guacamole (`guacd`, the webapp and Postgres, via Docker Compose) on a
guac-host and connects client machines to it through the VPS. Run after
`vps/` is live.

## Scripts, run in order

| # | Script | Runs on |
|---|---|---|
| 1 | `setup-ssh.sh` | guac-host, as `root` |
| 2 | `setup.sh` | guac-host, as the admin account |
| 3 | `setup.sh -a` | guac-host, as the admin account |

Steps 1–3 run once. After that, each client is added in three phases:

| Phase | Script | Runs on |
|---|---|---|
| a. Get the client's key | `client.sh --print-key` | client |
| b. Provision | `add-host.sh` | guac-host |
| c. Finalize | `client.sh --vps-ssh-host ...` | client |

On a fresh box, update and reboot first:

```
sudo apt update && sudo apt upgrade -y && sudo reboot
```

Skipping this can make `openssh-server` fail its postinstall restart (a
known Debian/Ubuntu race when systemd or the kernel upgrade in the same
transaction). If `sudo systemctl daemon-reload && sudo dpkg --configure -a`
doesn't fix it, retry from the machine's console rather than over SSH.

### 1. `setup-ssh.sh`: once, as `root`

```
sudo bash setup-ssh.sh -g <github-user> -i <key-id-chars> -e <you@example.com>
```

Creates the admin account, authorizes your key and hardens SSH. When it
finishes, reconnect as the account it names.

### 2. `setup.sh`: as the admin account

```
sudo bash setup.sh
```

Installs Docker, joins the tailnet and starts the Guacamole stack.

Change the default `guacadmin` login straight away. `guacadmin` can't
change its own password, so create a second admin user first and change
it from there.

### 3. `setup.sh -a`: once the VPS is reachable over the tailnet

```
sudo bash setup.sh -a -s <subdomain>
```

Publishes Guacamole on `<subdomain>.<domain>` through the shared tunnel
(default subdomain: `guac-test`). Switching subdomains is just re-running
with the new one; remove the old DNS record yourself in Cloudflare.

The first run may print a public key to authorize on the VPS for the
admin account there. Do that, then re-run `setup.sh -a`.

### a. Get the client's key: `client.sh --print-key`

On the client (clone this repo there, or copy `client.sh` and
`utils/sh/print.sh`):

```
bash client.sh --print-key [--protocol vnc|rdp]
```

Picks the protocol (default `vnc`), generates the client's key and, for
VNC, a password, and prints the flags to pass to `add-host.sh`. Safe to
re-run; it reprints the same values. VNC needs an Xorg session; on
Wayland, switch to Xorg or use `--protocol rdp`.

To change the VNC password later: `bash client.sh --set-password <new>`,
then update it on the VNC server and on each guac-host
(`add-host.sh --vnc-password`).

### b. Provision: `add-host.sh`

On the guac-host:

```
sudo bash add-host.sh --name <client-name> <flags printed in phase a>
```

Provisions the client's tunnel access on the VPS, adds the connection to
Guacamole, and prints the `client.sh` command for phase c. Re-running
updates the password; `-f` also rotates the client's VPS key.

### c. Finalize: `client.sh --vps-ssh-host ...`

On the client, run the command phase b printed. It installs the VNC or
RDP server if needed and a systemd service that keeps the tunnel to the
VPS up. Safe to re-run.

### Removing a client: `remove-host.sh`

On the guac-host:

```
sudo bash remove-host.sh --name <client-name>
```

Removes the client's VPS access and its Guacamole connection (prompts
unless `-y`). It doesn't touch the client: disable its tunnel and VNC/RDP
services there by hand.
