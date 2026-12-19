# utils/ps: Windows

PowerShell versions of the `utils/sh/` scripts, for Windows 10 (1809 or
later) and Windows 11. Each script is one self-contained file: it needs
none of the bash helpers, so it can also be copied over on its own.

## Before you start

Open PowerShell with **Run as administrator** (Start menu, right-click
*Windows PowerShell*). Every command below runs in that window.

**1. Install git** with winget (built into Windows 10/11):

```powershell
winget install --id Git.Git -e
```

Close the window and open a new elevated one, so `git` is on the PATH.

**2. Get the repository:**

```powershell
powershell    # only needed if the prompt doesn't start with PS (Command Prompt)
cd $env:USERPROFILE
git clone https://github.com/dhavids/server.git
cd server\utils\ps
```

Later, `git pull` in `server` updates it.

**3. Allow the script to run.** Windows blocks scripts by default, so
start each one through `powershell -ExecutionPolicy Bypass -File`, as
below. This applies to that one run only; the system policy is unchanged.

## SSH over Tailscale: `tailscale-ssh.ps1`

Installs Tailscale and joins the tailnet if needed (a login URL is shown
once), turns on Tailscale auto-update, installs and starts Windows' own
OpenSSH Server, and lets SSH in from the tailnet. Password login is
turned off once your account has a key.

**You must give it a key.** Windows can't use Tailscale SSH (Tailscale
has no SSH server for Windows), so being on the tailnet alone doesn't
let anyone log in: Windows' own SSH server only accepts the public keys
you authorize. The script refuses to start without one, unless your
account already has a key. Pass one of:

- `-GitHubUser <github-user> -KeyId <last-chars-of-key>`: takes the key
  from `github.com/<github-user>.keys` (public keys only) whose data ends
  in those characters, or
- `-PublicKey <file or key>`: the connecting machine's public key, either
  its `.pub` file copied over (e.g. `id_ed25519.pub`) or the line inside
  it pasted in quotes.

Either way the key is checked first (a private key file is refused), and
its type, `SHA256:` fingerprint and comment are shown before you confirm.
Compare the fingerprint with `ssh-keygen -lf ~/.ssh/id_ed25519.pub` on
the machine that will connect.

**It takes two runs, with a restart in between**, because Windows only
finishes installing OpenSSH Server after a restart. Use the same command
both times:

1. **Setup** installs Tailscale, joins the tailnet (open the login URL it
   prints) and installs OpenSSH Server. It then stops with
   `Setup done: restart Windows, then run the same command to configure`.
2. **Restart Windows.** Tailscale starts again by itself.
3. **Configure:** open an elevated PowerShell, `cd` back to
   `server\utils\ps` and run the same command. It starts sshd, adds your
   key, turns password login off, opens SSH to the tailnet only, and
   ends by printing the `ssh` command to use from your other machines.

If OpenSSH Server was already installed, one run does everything.

```powershell
# Report only: what is in place and what would change
powershell -ExecutionPolicy Bypass -File tailscale-ssh.ps1 -Check

# Apply, prompting before each change; authorizes one key from GitHub
powershell -ExecutionPolicy Bypass -File tailscale-ssh.ps1 -GitHubUser <github-user> -KeyId <last-chars-of-key>

# Or authorize a key yourself: a .pub file, or the key line in quotes
powershell -ExecutionPolicy Bypass -File tailscale-ssh.ps1 -PublicKey .\id_ed25519.pub
powershell -ExecutionPolicy Bypass -File tailscale-ssh.ps1 -PublicKey "ssh-ed25519 AAAA... me@laptop"
```

Before the configure run turns password login off, check from another
machine that the key logs you in (`ssh <you>@<this-pc>`).

This is the Windows equivalent of `utils/sh/tailscale-ssh.sh
--pub_key_only`. On Linux the default needs no key at all: Tailscale SSH
lets in whoever the tailnet's access rules allow, and the GitHub key
import is only used with `--pub_key_only`.

Options (`-Help` for the full text, `-ListSteps` for the steps):

| Option | What it does |
|---|---|
| `-User NAME` | Account to authorize and print in the connect line (default: you) |
| `-PublicKey FILE\|"KEY"` | Add this public key, from a `.pub` file or the key line (instead of `-GitHubUser`) |
| `-GitHubUser`, `-KeyId` | Add the key from `github.com/<user>.keys` whose data ends in `-KeyId` (3+ characters) |
| `-TailnetOnly` | On a machine that already had SSH, also disable its default OpenSSH firewall rule, so SSH only works over the tailnet |
| `-KeepPublic` | When the script installs OpenSSH, keep Windows' general port-22 rule open (fresh installs are tailnet-only otherwise) |
| `-Check` | Report only, change nothing |
| `-Yes` | Don't prompt before changes |
| `-Only`, `-Skip`, `-Start` | Run some steps only, e.g. `-Only verify` |

### Notes

- **Admin keys live elsewhere.** For an account in the Administrators
  group, sshd ignores `~\.ssh\authorized_keys` and reads
  `C:\ProgramData\ssh\administrators_authorized_keys`, which only
  Administrators and SYSTEM may access. The script writes the key to the
  right file and sets that access.
- **Password login.** The script adds `PasswordAuthentication no` at the
  top of `C:\ProgramData\ssh\sshd_config` and keeps the old file as
  `sshd_config.bak-<time>`. Confirm you can log in with your key from
  another machine before letting it do this; restarting sshd can drop
  open SSH sessions, so run it from the console or RDP.
- **Firewall.** Installing OpenSSH makes Windows open port 22 on every
  network (rule `OpenSSH-Server-In-TCP`). The script always adds its own
  rule for tailnet addresses. When the script installed OpenSSH (setup
  leaves a marker, `C:\ProgramData\tailscale-ssh-fresh`, so configure
  knows), it then disables Windows' rule, so SSH works over the tailnet
  only (`-KeepPublic` keeps it). On a machine that already had SSH it
  leaves that rule alone unless you pass `-TailnetOnly`, so an existing
  route keeps working. Check it with
  `Get-NetFirewallRule -Name OpenSSH-Server-In-TCP`.
- **First login as another account.** `-User` must have logged in to
  Windows once, so its profile folder exists.

### Undo

```powershell
Enable-NetFirewallRule -Name OpenSSH-Server-In-TCP          # reopen port 22 to all
Remove-NetFirewallRule -Name OpenSSH-Tailscale-In-TCP       # the tailnet rule
Copy-Item C:\ProgramData\ssh\sshd_config.bak-<time> C:\ProgramData\ssh\sshd_config
Restart-Service sshd                                        # after restoring the config
```
