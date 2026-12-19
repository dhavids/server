# utils

Helpers for the rest of the repository, and scripts that run on any
machine on their own.

| Task | Linux (`sh/`) | Windows (`ps/`) |
|---|---|---|
| SSH over Tailscale | `tailscale-ssh.sh` | `tailscale-ssh.ps1`, see [`ps/README.md`](ps/README.md) |
| Install docker, tailscale, ... | `install-req.sh` | Tailscale and OpenSSH only, by `tailscale-ssh.ps1` |
| Admin account and SSH hardening | `setup-ssh.sh` (run by `vps/` and `guac/`) | not needed |

## Linux

Run from the repository root.

### SSH over Tailscale

```bash
sudo bash utils/sh/tailscale-ssh.sh --check   # report only
sudo bash utils/sh/tailscale-ssh.sh           # apply, prompting before each change
```

By default it turns on Tailscale SSH: the tailnet's SSH policy decides
who logs in (it needs an `ssh` rule for the machine) and no key is
needed. `--pub_key_only` uses the machine's own sshd over the tailnet
instead and turns password login off, so give it a key with
`-k <.pub file or key line>` or `-g <github-user> -i <last-chars>`:

```bash
sudo bash utils/sh/tailscale-ssh.sh --pub_key_only -k ~/.ssh/id_ed25519.pub
```

`--nopasswd` also lets `--user` use sudo without a password.

### Requirements

```bash
sudo bash utils/sh/install-req.sh --user <name> docker tailscale
```

Each name is a file in `conf/` (`cloudflared`, `docker`, `openssh`,
`sudo-nopasswd`, `tailscale`) and is installed only if missing. `docker`
also adds `--user` to the docker group.

`print.sh`, `guard.sh` and `github_keys.sh` are sourced by the other
scripts, not run.
