# utils

Helpers shared by the rest of the repository, and scripts you can run on
any machine on their own. Pick the folder for the machine you are on:

| Folder | For | Language |
|---|---|---|
| `sh/` | Ubuntu, Debian, Raspberry Pi OS | bash |
| `conf/` | requirement definitions used by `sh/install-req.sh` | bash |
| `ps/` | Windows 10/11, see [`ps/README.md`](ps/README.md) | PowerShell |

Both sides follow the same steps, flags and `[info]`/`[warn]` output, so a
run reads the same on either.

## Which script for what

| Task | Linux | Windows |
|---|---|---|
| SSH over Tailscale | `sh/tailscale-ssh.sh` | `ps/tailscale-ssh.ps1` |
| Install a requirement (docker, tailscale, ...) | `sh/install-req.sh` | Tailscale and OpenSSH only, inside `tailscale-ssh.ps1` |
| New admin account and SSH hardening | `sh/setup-ssh.sh` (via `vps/` or `guac/`) | not needed |
| Get git | `sudo apt install git` | `winget install --id Git.Git -e` |

## Linux: `sh/` and `conf/`

Run from the repository root, with `sudo`.

### SSH over Tailscale

```bash
sudo bash utils/sh/tailscale-ssh.sh --check   # report only; prints the ssh line
sudo bash utils/sh/tailscale-ssh.sh           # apply, prompting before each change
```

By default it turns on Tailscale SSH: logins are authorised by the
tailnet's SSH policy, which needs an `ssh` rule covering the machine, and
no key is needed on it. `--pub_key_only` uses the machine's own sshd over
the tailnet instead and turns password login off, so `--user` needs a key:
add one with `-k <.pub file or key line>` or `-g <github-user> -i
<last-chars>`. The key is checked and its fingerprint shown before it is
added; `-k`/`-g` are refused without `--pub_key_only`. `--nopasswd` also
lets `--user` use sudo without a password; it runs last, after SSH is set
up.

```bash
sudo bash utils/sh/tailscale-ssh.sh --pub_key_only -k ~/.ssh/id_ed25519.pub
```

### Requirements

```bash
sudo bash utils/sh/install-req.sh --user <name> docker tailscale
```

Each name is a file in `conf/` (`cloudflared`, `docker`, `openssh`,
`sudo-nopasswd`, `tailscale`) that installs it only if missing. `docker`
also adds `--user` to the docker group, and works on Ubuntu, Debian and
Raspberry Pi OS.

### Shared helpers

`print.sh` (the `[info]`/`[warn]` lines), `guard.sh` (root and hardening
checks) and `github_keys.sh` (pick one key from `github.com/<user>.keys`)
are sourced by the other scripts, not run.

## Windows: `ps/`

See [`ps/README.md`](ps/README.md): installing git with winget, getting
the repository, and running `tailscale-ssh.ps1`.
