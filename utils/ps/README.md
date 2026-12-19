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

```powershell
# Report only: what is in place and what would change
powershell -ExecutionPolicy Bypass -File tailscale-ssh.ps1 -Check

# Apply, prompting before each change; authorizes one key from GitHub
powershell -ExecutionPolicy Bypass -File tailscale-ssh.ps1 -GitHubUser <github-user> -KeyId <last-chars-of-key>
```

It ends by printing the `ssh` command to use from your other machines.

Unlike Linux, Windows has no Tailscale SSH, so this always uses the
machine's own SSH server: the Linux equivalent is
`utils/sh/tailscale-ssh.sh --pub_key_only`.

Options (`-Help` for the full text, `-ListSteps` for the steps):

| Option | What it does |
|---|---|
| `-User NAME` | Account to authorize and print in the connect line (default: you) |
| `-GitHubUser`, `-KeyId` | Add the key from `github.com/<user>.keys` whose data ends in `-KeyId` (3+ characters) |
| `-TailnetOnly` | Also disable the default OpenSSH firewall rule, so SSH only works over the tailnet |
| `-Check` | Report only, change nothing |
| `-Yes` | Don't prompt before changes |
| `-Only`, `-Skip`, `-Start` | Run some steps only, e.g. `-Only verify` |

### Good to know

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
- **Firewall.** Installing OpenSSH opens port 22 on every network. The
  script adds its own rule for tailnet addresses and leaves that one open
  unless you pass `-TailnetOnly`.
- **First login as another account.** `-User` must have logged in to
  Windows once, so its profile folder exists.

### Undo

```powershell
Enable-NetFirewallRule -Name OpenSSH-Server-In-TCP          # after -TailnetOnly
Remove-NetFirewallRule -Name OpenSSH-Tailscale-In-TCP       # the tailnet rule
Copy-Item C:\ProgramData\ssh\sshd_config.bak-<time> C:\ProgramData\ssh\sshd_config
Restart-Service sshd                                        # after restoring the config
```
