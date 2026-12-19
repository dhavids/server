# utils/ps: Windows

PowerShell scripts for Windows 10 (1809 or later) and 11. Each is one
file and also works copied over on its own.

## Get the scripts

In PowerShell opened with **Run as administrator** (type `powershell`
first if the prompt doesn't start with `PS`):

```powershell
winget install --id Git.Git -e
```

Open a new administrator window so `git` is found, then:

```powershell
cd $env:USERPROFILE
git clone https://github.com/dhavids/server.git
cd server\utils\ps
```

`git pull` in `server` updates it.

## SSH over Tailscale: `tailscale-ssh.ps1`

Lets your other machines SSH into this PC over Tailscale, with key login
only. Windows has no Tailscale SSH, so give it the public key of the
machine you will connect from:

```powershell
# A key from github.com/<user>.keys, picked by the last characters of its data
powershell -ExecutionPolicy Bypass -File tailscale-ssh.ps1 -GitHubUser <user> -KeyId <chars>

# Or the key itself: its .pub file, or the line inside it in quotes
powershell -ExecutionPolicy Bypass -File tailscale-ssh.ps1 -PublicKey .\id_ed25519.pub
powershell -ExecutionPolicy Bypass -File tailscale-ssh.ps1 -PublicKey "ssh-ed25519 AAAA... me@pc"
```

`-ExecutionPolicy Bypass` applies to that run only. The key's
fingerprint is shown before it is added: compare it with
`ssh-keygen -lf ~/.ssh/id_ed25519.pub` on the connecting machine.

On a machine without OpenSSH Server it takes two runs of the same
command:

1. **Setup** installs Tailscale, joins the tailnet (open the login URL it
   prints) and installs OpenSSH Server, then stops with `Setup done`.
2. **Restart Windows**: OpenSSH only finishes installing after it.
3. **Configure** limits SSH to the tailnet first, then adds the key,
   turns password login off, and prints the `ssh` command to connect
   with.

Before you let it turn password login off, check from another device
that `ssh <you>@<this-pc>` logs in with the key.

| Option | What it does |
|---|---|
| `-Check` | Report what is in place and what would change |
| `-User NAME` | Account to authorize (default: you); must have logged in once |
| `-TailnetOnly` | On a PC that already had SSH, close port 22 to other networks |
| `-KeepPublic` | When the script installs OpenSSH, keep port 22 open to all networks |
| `-Yes` | Don't prompt before changes |
| `-Only`, `-Skip`, `-Start` | Run some steps only, e.g. `-Only firewall` (`-ListSteps`) |

### Notes

- Keys of administrator accounts go in
  `C:\ProgramData\ssh\administrators_authorized_keys`, not `~\.ssh`.
- Windows' rule `OpenSSH-Server-In-TCP` opens port 22 to every network.
  The script disables it only when it installed OpenSSH itself;
  otherwise pass `-TailnetOnly`.
- Turning password login off restarts sshd, which can drop open SSH
  sessions; the old config is kept as `sshd_config.bak-<time>`.

### Undo

```powershell
Enable-NetFirewallRule -Name OpenSSH-Server-In-TCP          # reopen port 22 to all
Remove-NetFirewallRule -Name OpenSSH-Tailscale-In-TCP       # the tailnet rule
Copy-Item C:\ProgramData\ssh\sshd_config.bak-<time> C:\ProgramData\ssh\sshd_config
Restart-Service sshd                                        # after restoring the config
```
