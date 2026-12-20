#!/bin/bash
# Makes SSH reachable over Tailscale without closing any existing path:
# installs Tailscale and joins the tailnet if needed, turns on its
# auto-update, then by default enables Tailscale SSH, so logins are
# authorised by the tailnet's SSH policy and need no key on the box.
# --pub_key_only instead exposes the box's own sshd over the tailnet with
# key-only login. On a box that got Tailscale from here and had no SSH
# key set up, Tailscale SSH replaces sshd's password login, which is turned
# off. Never enables or tightens ufw, never removes sshd
# listen/port/user config, never restarts sshd (reload only, so open
# sessions stay up). See --help and --list-steps.
set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/print.sh"
source "$SCRIPT_DIR/guard.sh"
source "$SCRIPT_DIR/github_keys.sh"

readonly AUTH_DROPIN="/etc/ssh/sshd_config.d/05-pubkey-only.conf"
readonly LISTEN_DROPIN="/etc/ssh/sshd_config.d/06-tailscale-listen.conf"
readonly SYSCTL_DROPIN="/etc/sysctl.d/60-tailscale-ssh.conf"
# Left by the install step when Tailscale was missing, kept until the
# password-off step is done, so a re-run after a failure still knows
readonly FRESH_MARKER="/var/lib/tailscale-ssh/fresh"

ADMIN_USER="${SUDO_USER:-}"
ASSUME_YES="0"
CHECK_ONLY="0"
PUBKEY_ONLY="0"
NOPASSWD="0"
PUBKEY=""
GITHUB_USER=""
KEY_ID=""
KEY_LINE=""
ONLY=""
SKIP=""
START=""

TS_IP=""
TS_IFACE=""
TS_NAME=""
SSH_UNIT=""
SSHD_CONF=""
CHANGES="0"


# Usage

usage() {
    cat << 'USAGE'
Usage: sudo bash tailscale-ssh.sh [options]

Installs Tailscale and joins the tailnet if needed (a login URL is shown
once), turns on Tailscale auto-update, then by default enables Tailscale
SSH: logins over the tailnet are authorised by the tailnet's SSH policy, so
no key is needed on this box. Only adds access — any existing SSH path
(public IP, LAN, other keys/ports) keeps working.

Optional:
  --nopasswd       Also let --user run sudo without a password
  --pub_key_only   Use this box's own sshd over the tailnet instead, with
                   key-only login (the user needs an authorized key here)
  -k, --pubkey VALUE
                   With --pub_key_only: authorize this key for --user — a
                   .pub file or the key line itself. It is checked, and its
                   fingerprint shown before it is added
  -g, --github-user NAME
                   With --pub_key_only: authorize the key from
                   github.com/NAME.keys that --key-id picks (instead of -k)
  -i, --key-id ID  At least 3 trailing characters of the -g key's data
  -u, --user NAME  Account shown in the connect line and given --nopasswd;
                   with --pub_key_only, must have an authorized key before
                   password login is turned off (default: whoever ran sudo)
  -c, --check      Report the current state and what would change, then
                   exit without changing anything
  -y, --yes        Don't prompt before changing tailscale, sshd or sysctl
                   (joining the tailnet still needs the login URL opened)
  --only STEPS     Run only these comma-separated steps
  --skip STEPS     Run all steps except these comma-separated ones
  --start STEP     Resume from this step onward (skip everything before it)
  --list-steps     Print available steps and exit
  -h, --help       Show this help and exit
USAGE
}

list_steps() {
    cat << 'STEPS'
Always first:
  install        Install Tailscale, unless already installed.
  join           'tailscale up' unless already joined, then turn on
                 Tailscale auto-update.

Then (read-only) report what the steps below would change.

Default steps:
  tailscale-ssh  'tailscale set --ssh', unless already on.
  password-off   Only if this script installed Tailscale, --user has no
                 SSH key and sshd allows password login: add
                 05-pubkey-only.conf and reload sshd, leaving Tailscale
                 SSH as the way in.
  verify         Check Tailscale SSH is on and print how to connect.

--pub_key_only steps:
  keys           Only with -k or -g: add that key to --user's
                 ~/.ssh/authorized_keys, after showing its fingerprint.
  auth           Only if password/keyboard-interactive login is on: confirm
                 --user has a key, then add 05-pubkey-only.conf and reload
                 sshd. Already key-only: nothing changes.
  listen         Only if sshd is bound to specific addresses that exclude
                 the tailnet IP: add the tailnet IP as an extra ListenAddress
                 and allow binding it before tailscaled is up at boot.
  firewall       Only if ufw is active: allow each sshd port in on the
                 Tailscale interface. Inactive ufw stays inactive.
  verify         Check sshd answers on the tailnet IP and print how to connect.

Always last:
  nopasswd       Only with --nopasswd: let --user sudo without a password.
STEPS
}


# Helpers

should_run() {
    local step="$1"
    if [[ -n "$ONLY" ]]; then
        case ",$ONLY," in *",$step,"*) return 0 ;; *) return 1 ;; esac
    fi
    if [[ -n "$START" ]]; then
        if [[ "$step" == "$START" ]]; then STARTED="1"; fi
        [[ "${STARTED:-}" == "1" ]]
        return
    fi
    if [[ -n "$SKIP" ]]; then
        case ",$SKIP," in *",$step,"*) return 1 ;; *) return 0 ;; esac
    fi
    return 0
}

confirm() {
    local prompt="$1"
    [[ "$ASSUME_YES" == "1" ]] && return 0
    local reply
    read -rp "$prompt [y/N] " reply
    [[ "$reply" =~ ^[Yy]$ ]]
}

tailscale_ssh_on() {
    [[ "$(tailscale debug prefs 2> /dev/null || true)" == *'"RunSSH": true'* ]]
}

auto_update_on() {
    [[ "$(tailscale debug prefs 2> /dev/null || true)" == *'"Apply": true'* ]]
}

# Prints --user's ~/.ssh/authorized_keys path.
user_keys_file() {
    echo "$(getent passwd "$ADMIN_USER" | cut -d: -f6)/.ssh/authorized_keys"
}

# Succeeds when --user's authorized_keys holds at least one key.
user_has_keys() {
    local file
    file="$(user_keys_file)"
    [[ -f "$file" ]] && grep -qvE '^[[:space:]]*(#|$)' "$file"
}

# Succeeds when $KEY_LINE's key data is already in --user's authorized_keys.
key_authorized() {
    local file
    file="$(user_keys_file)"
    [[ -f "$file" ]] && grep -qF "$(awk '{print $2}' <<< "$KEY_LINE")" "$file"
}

# Effective sshd config, scoped to --user arriving over the tailnet so any
# Match block that applies to that login is included.
sshd_effective() {
    if [[ -n "$ADMIN_USER" ]]; then
        sshd -T -C "user=$ADMIN_USER,host=$(hostname),addr=$TS_IP"
    else
        sshd -T
    fi
}

# Prints every value of one sshd -T keyword (lowercase), one line each.
sshd_value() {
    awk -v k="$1" '$1 == k { $1 = ""; sub(/^ /, ""); print }' <<< "$SSHD_CONF"
}

password_login_on() {
    [[ "$(sshd_value passwordauthentication)" == "yes" ]] && return 0
    [[ "$(sshd_value kbdinteractiveauthentication)" == "yes" ]] && return 0
    [[ "$(sshd_value challengeresponseauthentication)" == "yes" ]]
}

# True if sshd listens on a wildcard address or already on the tailnet IP.
listen_reachable() {
    local addr
    while IFS= read -r addr; do
        case "$addr" in
            0.0.0.0:*|"[::]:"*|"$TS_IP:"*) return 0 ;;
        esac
    done <<< "$(sshd_value listenaddress)"
    return 1
}

ufw_active() {
    command -v ufw &> /dev/null && [[ "$(ufw status 2> /dev/null)" == "Status: active"* ]]
}

reload_sshd() {
    if ! sshd -t; then
        print_error "sshd -t rejected the new config"
        return 1
    fi
    if systemctl is-active --quiet "$SSH_UNIT"; then
        systemctl reload "$SSH_UNIT"
    fi
}

# Prints the ssh line(s) to reach this box over the tailnet, by MagicDNS
# name and by IP, for each port given (one per line).
print_connect() {
    local port flag user="${ADMIN_USER:-<user>}"
    while IFS= read -r port; do
        [[ -z "$port" ]] && continue
        flag=""
        [[ "$port" != "22" ]] && flag="-p $port "
        [[ -n "$TS_NAME" ]] && print_info "Connect: ssh ${flag}${user}@${TS_NAME}"
        print_info "Connect: ssh ${flag}${user}@${TS_IP}"
    done <<< "$1"
}


# Detect

# Returns 1 if tailscale is missing or not joined to a tailnet; exits if sshd -T fails.
detect() {
    command -v tailscale &> /dev/null || return 1
    TS_IP="$(tailscale ip -4 2> /dev/null | head -n 1 || true)"
    [[ -n "$TS_IP" ]] || return 1
    TS_IFACE="$(ip -o -4 addr show | awk -v ip="$TS_IP" \
        '{ split($4, a, "/"); if (a[1] == ip) { print $2; exit } }')"
    TS_NAME="$(tailscale status --self --peers=false 2> /dev/null \
        | awk 'NR == 1 { print $2 }' || true)"

    # sshd is only required for --pub_key_only; otherwise it is just reported.
    if command -v sshd &> /dev/null; then
        if systemctl cat ssh.service &> /dev/null; then
            SSH_UNIT="ssh"
        else
            SSH_UNIT="sshd"
        fi
        # ssh.service creates /run/sshd on start; sshd -T fails without it
        mkdir -p /run/sshd
        SSHD_CONF="$(sshd_effective)" || {
            print_error "sshd -T rejected the config — see its message above"
            exit 1
        }
    elif [[ "$PUBKEY_ONLY" == "1" ]]; then
        print_error "sshd is not installed — see utils/conf/openssh.conf"
        exit 1
    fi
}


# Steps

step_install() {
    if ! command -v tailscale &> /dev/null; then
        mkdir -p "$(dirname "$FRESH_MARKER")"
        touch "$FRESH_MARKER"
    fi
    bash "$SCRIPT_DIR/install-req.sh" tailscale
}

step_join() {
    if tailscale ip -4 &> /dev/null; then
        print_info "join: already on the tailnet ($(tailscale ip -4 | head -n 1))"
    else
        print_info "join: running 'tailscale up' — open the URL it prints to log in"
        tailscale up
        if ! tailscale ip -4 &> /dev/null; then
            print_error "join: 'tailscale up' returned but no tailnet IP is assigned"
            exit 1
        fi
    fi

    if auto_update_on; then
        print_info "join: auto-update already on"
    elif tailscale set --auto-update; then
        print_info "join: auto-update turned on"
    else
        print_warn "join: auto-update not supported by this install — left off"
    fi
}

step_nopasswd() {
    bash "$SCRIPT_DIR/install-req.sh" --user "$ADMIN_USER" sudo-nopasswd
}

step_check() {
    print_info "Tailnet: $TS_IP on ${TS_IFACE:-<no interface: userspace networking>}"
    # Auto-update is reported only: some installs can't turn it on.
    if auto_update_on; then
        print_info "auto-update: on"
    else
        print_info "auto-update: off — the join step turns it on"
    fi

    if [[ "$PUBKEY_ONLY" != "1" ]]; then
        if tailscale_ssh_on; then
            print_info "tailscale-ssh: already on — no change"
        else
            print_info "tailscale-ssh: off — would run 'tailscale set --ssh'"
            CHANGES="1"
        fi
        if [[ -z "$SSHD_CONF" ]]; then
            print_info "sshd: not installed"
            return
        fi
        local auth="password login on"
        password_login_on || auth="key-only"
        print_info "sshd: port(s) $(sshd_value port | paste -sd, -), $auth"
        if [[ -f "$FRESH_MARKER" ]] && password_login_on && ! user_has_keys; then
            print_info "password-off: fresh box, no key — would turn password login off"
            CHANGES="1"
        fi
        if ! listen_reachable; then
            print_info "sshd: bound to $(sshd_value listenaddress | paste -sd' ' -) only"
            print_info "sshd: not on the tailnet IP (--pub_key_only adds it)"
        fi
        return
    fi

    if [[ -n "$KEY_LINE" ]]; then
        if key_authorized; then
            print_info "keys: $(pubkey_description "$KEY_LINE") already authorized"
        else
            print_info "keys: would add $(pubkey_description "$KEY_LINE")"
            CHANGES="1"
        fi
    fi

    local ports
    ports="$(sshd_value port | paste -sd, -)"
    print_info "sshd: unit $SSH_UNIT, port(s) $ports"
    print_info "sshd listens on: $(sshd_value listenaddress | paste -sd' ' -)"
    if password_login_on; then
        print_info "auth: password login is ON — would add $AUTH_DROPIN"
        CHANGES="1"
    else
        print_info "auth: already key-only — no change"
    fi
    if [[ -z "$TS_IFACE" ]]; then
        print_warn "userspace networking: listen/firewall steps will be skipped"
    elif listen_reachable; then
        print_info "listen: already reachable on $TS_IP — no change"
    else
        print_info "listen: restricted — would add ListenAddress $TS_IP"
        CHANGES="1"
    fi
    if ufw_active; then
        print_info "firewall: ufw active — would allow port(s) $ports in on $TS_IFACE"
        CHANGES="1"
    else
        print_info "firewall: ufw not active — no change"
    fi
    if [[ "$(iptables -S INPUT 2> /dev/null || true)" == "-P INPUT DROP"* ]]; then
        print_warn "iptables INPUT policy is DROP outside ufw — not touched here"
    fi
}

# Reported after step_check, in the order the steps run.
check_nopasswd() {
    [[ "$NOPASSWD" == "1" ]] || return 0
    if [[ -f "/etc/sudoers.d/$ADMIN_USER" ]]; then
        print_info "nopasswd: already set for $ADMIN_USER"
    else
        print_info "nopasswd: would let $ADMIN_USER sudo without a password"
        CHANGES="1"
    fi
}

step_tailscale_ssh() {
    if tailscale_ssh_on; then
        print_info "tailscale-ssh: already on — no change"
        return
    fi
    if grep -qx 22 <<< "$(sshd_value port)"; then
        print_warn "Tailscale SSH will answer port 22 on $TS_IP, sshd keeps the rest"
    fi
    confirm "Enable Tailscale SSH ('tailscale set --ssh')?" \
        || { print_warn "tailscale-ssh: skipped, nothing changed"; return; }
    tailscale set --ssh
    print_info "tailscale-ssh: enabled"
}

# A box that got Tailscale from here with no SSH key never used sshd on
# purpose: once Tailscale SSH is on, its password login only adds exposure.
step_password_off() {
    [[ -f "$FRESH_MARKER" ]] || return 0
    if [[ -z "$SSHD_CONF" ]] || ! password_login_on; then
        rm -f "$FRESH_MARKER"
        return
    fi
    if [[ -z "$ADMIN_USER" ]] || user_has_keys; then
        print_info "password-off: ${ADMIN_USER:-root} has SSH set up — sshd left as is"
        rm -f "$FRESH_MARKER"
        return
    fi
    if ! tailscale_ssh_on; then
        print_warn "password-off: Tailscale SSH is off — password login left on"
        return
    fi
    confirm "Turn sshd password login off? Tailscale SSH stays the way in." \
        || { print_warn "password-off: skipped, nothing changed"; return; }

    {
        echo "PasswordAuthentication no"
        echo "KbdInteractiveAuthentication no"
    } > "$AUTH_DROPIN"
    reload_sshd || { rm -f "$AUTH_DROPIN"; exit 1; }
    # An earlier line in sshd_config (first match wins) can still win
    SSHD_CONF="$(sshd_effective)"
    if password_login_on; then
        rm -f "$AUTH_DROPIN"
        reload_sshd
        print_warn "password-off: an earlier sshd_config line allows passwords"
        print_warn "password-off: reverted, password login left on"
        return
    fi
    rm -f "$FRESH_MARKER"
    print_info "password-off: sshd password login off — log in with Tailscale SSH"
}

step_keys() {
    local file dir
    file="$(user_keys_file)"
    dir="$(dirname "$file")"
    print_info "keys: $(pubkey_description "$KEY_LINE")"
    if key_authorized; then
        print_info "keys: already in $file"
        return
    fi
    if ! confirm "Add this key to $file?"; then
        print_warn "keys: skipped, nothing changed"
        return
    fi

    mkdir -p "$dir"
    echo "$KEY_LINE" >> "$file"
    chmod 700 "$dir"
    chmod 600 "$file"
    chown "$ADMIN_USER:" "$dir" "$file"
    print_info "keys: added to $file"
}

step_auth() {
    if ! password_login_on; then
        print_info "auth: password login already off — sshd auth left untouched"
        return
    fi
    if [[ "$(sshd_value authenticationmethods)" != "any" ]]; then
        print_warn "auth: AuthenticationMethods is customised (e.g. MFA) — left as is"
        return
    fi
    if [[ "$(sshd_value pubkeyauthentication)" != "yes" ]]; then
        print_error "auth: PubkeyAuthentication is off — key-only would lock out"
        exit 1
    fi
    if [[ -z "$ADMIN_USER" ]]; then
        print_error "auth: --user is required (couldn't infer it from \$SUDO_USER)"
        exit 1
    fi

    # Check --user has a key in one of sshd's AuthorizedKeysFile paths
    local home files file found=""
    home="$(getent passwd "$ADMIN_USER" | cut -d: -f6)"
    if [[ -z "$home" ]]; then
        print_error "auth: no such user: $ADMIN_USER"
        exit 1
    fi
    if [[ "$(sshd_value authorizedkeyscommand)" != "none" ]]; then
        print_warn "auth: keys come from AuthorizedKeysCommand — can't check them here"
        found="command"
    fi
    read -ra files <<< "$(sshd_value authorizedkeysfile)"
    for file in "${files[@]}"; do
        file="${file//%h/$home}"
        file="${file//%u/$ADMIN_USER}"
        file="${file//%%/%}"
        [[ "$file" != /* ]] && file="$home/$file"
        if [[ -z "$found" && -f "$file" ]] && grep -qvE '^[[:space:]]*(#|$)' "$file"; then
            print_info "auth: found an authorized key for $ADMIN_USER in $file"
            found="$file"
        fi
    done
    if [[ -z "$found" ]]; then
        print_error "auth: no authorized key for $ADMIN_USER in: ${files[*]}"
        print_hint "Pass -k <.pub file or key> or -g/-i to add one."
        exit 1
    fi

    local include='^[[:space:]]*Include[[:space:]]+(/etc/ssh/)?sshd_config\.d/\*\.conf'
    if ! grep -qiE "$include" /etc/ssh/sshd_config; then
        print_error "auth: /etc/ssh/sshd_config has no 'Include sshd_config.d/*.conf'."
        print_hint "Set 'PasswordAuthentication no' there by hand, or add the Include."
        exit 1
    fi

    local prompt="Turn password login off? Open sessions stay up. First confirm"
    prompt+=" $ADMIN_USER logs in with a key from a second terminal."
    confirm "$prompt" || { print_warn "auth: skipped, nothing changed"; return; }

    {
        echo "PasswordAuthentication no"
        echo "KbdInteractiveAuthentication no"
    } > "$AUTH_DROPIN"
    reload_sshd || { rm -f "$AUTH_DROPIN"; exit 1; }

    # An earlier line in sshd_config (first match wins) can still win.
    SSHD_CONF="$(sshd_effective)"
    if password_login_on; then
        rm -f "$AUTH_DROPIN"
        reload_sshd
        print_error "auth: an earlier sshd_config line allows passwords — reverted"
        exit 1
    fi
    print_info "auth: password login off, sshd reloaded"
}

step_listen() {
    if [[ -z "$TS_IFACE" ]]; then
        print_info "listen: userspace networking — skipped"
        return
    fi
    if listen_reachable; then
        print_info "listen: sshd already reachable on $TS_IP — no change"
        return
    fi

    local prompt="Add ListenAddress $TS_IP to sshd, and set net.ipv4.ip_nonlocal_bind=1"
    prompt+=" so sshd can bind it before tailscaled is up at boot?"
    confirm "$prompt" || { print_warn "listen: skipped, nothing changed"; return; }

    echo "ListenAddress $TS_IP" > "$LISTEN_DROPIN"

    # Without an Include of sshd_config.d, the drop-in is silently ignored.
    SSHD_CONF="$(sshd_effective)"
    if ! listen_reachable; then
        rm -f "$LISTEN_DROPIN"
        print_error "listen: sshd ignores $LISTEN_DROPIN (no Include?) — reverted"
        print_hint "Add 'ListenAddress $TS_IP' to /etc/ssh/sshd_config by hand."
        exit 1
    fi

    echo "net.ipv4.ip_nonlocal_bind = 1" > "$SYSCTL_DROPIN"
    sysctl -q -p "$SYSCTL_DROPIN"
    reload_sshd || { rm -f "$LISTEN_DROPIN"; exit 1; }

    # Socket-activated sshd takes its listen addresses from ssh.socket.
    if systemctl is-active --quiet ssh.socket; then
        systemctl daemon-reload
        systemctl restart ssh.socket
    fi
    print_info "listen: added ListenAddress $TS_IP"
}

step_firewall() {
    if [[ -z "$TS_IFACE" ]]; then
        print_info "firewall: userspace networking — skipped"
        return
    fi
    if ! ufw_active; then
        print_info "firewall: ufw not active — left as is"
        return
    fi
    local port
    while IFS= read -r port; do
        ufw allow in on "$TS_IFACE" to any port "$port" proto tcp \
            comment "ssh over tailscale"
    done <<< "$(sshd_value port)"
    print_info "firewall: ssh allowed in on $TS_IFACE"
}

step_verify() {
    local port ports="" banner
    if [[ "$PUBKEY_ONLY" != "1" ]] && tailscale_ssh_on; then
        print_info "verify: Tailscale SSH is on"
        print_hint "Logins need an 'ssh' rule in the tailnet policy covering this box"
        print_connect "22"
        return
    fi
    if [[ "$PUBKEY_ONLY" != "1" ]]; then
        print_warn "verify: Tailscale SSH is off — checking sshd on the tailnet instead"
    fi
    if [[ -z "$SSHD_CONF" ]]; then
        print_warn "verify: sshd not installed — SSH is not reachable over the tailnet"
        return
    fi

    # Each sshd port counts only if it answers with an SSH banner.
    while IFS= read -r port; do
        banner="$(timeout 5 bash -c \
            "exec 3<>/dev/tcp/$TS_IP/$port && head -c 7 <&3" 2> /dev/null || true)"
        if [[ "$banner" == SSH-* ]]; then
            print_info "verify: sshd answers on $TS_IP:$port"
            ports+="$port"$'\n'
        else
            print_warn "verify: no SSH banner on $TS_IP:$port"
        fi
    done <<< "$(sshd_value port)"
    if [[ -z "$ports" ]]; then
        print_warn "verify: SSH is not reachable over the tailnet"
        return
    fi
    password_login_on && print_warn "verify: sshd still allows password login"
    print_connect "$ports"
}


# Flag parsing

while [[ $# -gt 0 ]]; do
    case "$1" in
        --pub_key_only) PUBKEY_ONLY="1"; shift ;;
        --nopasswd) NOPASSWD="1"; shift ;;
        -k|--pubkey) PUBKEY="$2"; shift 2 ;;
        -g|--github-user) GITHUB_USER="$2"; shift 2 ;;
        -i|--key-id) KEY_ID="$2"; shift 2 ;;
        -u|--user) ADMIN_USER="$2"; shift 2 ;;
        -c|--check) CHECK_ONLY="1"; shift ;;
        -y|--yes) ASSUME_YES="1"; shift ;;
        --only) ONLY="$2"; shift 2 ;;
        --skip) SKIP="$2"; shift 2 ;;
        --start) START="$2"; shift 2 ;;
        --list-steps) list_steps; exit 0 ;;
        -h|--help) usage; exit 0 ;;
        *) print_error "Unknown flag: $1"; usage; exit 1 ;;
    esac
done

require_root || { usage; exit 1; }
if [[ "$NOPASSWD" == "1" && ( -z "$ADMIN_USER" || "$ADMIN_USER" == "root" ) ]]; then
    print_error "--nopasswd needs a non-root account: run via sudo, or pass --user NAME"
    exit 1
fi
if [[ "$NOPASSWD" == "1" ]] && ! id "$ADMIN_USER" &> /dev/null; then
    print_error "--nopasswd: no such user: $ADMIN_USER"
    exit 1
fi
if [[ -n "$PUBKEY$GITHUB_USER" ]]; then
    # Tailscale SSH authorises logins by the tailnet policy, never by keys
    if [[ "$PUBKEY_ONLY" != "1" ]]; then
        print_error "-k/-g only apply with --pub_key_only (Tailscale SSH needs no key)"
        exit 1
    fi
    if [[ -n "$PUBKEY" && -n "$GITHUB_USER" ]]; then
        print_error "Use -k or -g, not both"
        exit 1
    fi
    if [[ -z "$ADMIN_USER" || "$ADMIN_USER" == "root" ]] ||
        ! id "$ADMIN_USER" &> /dev/null; then
        print_error "-k/-g need an existing non-root --user to authorize the key for"
        exit 1
    fi
    if [[ -n "$GITHUB_USER" ]]; then
        [[ -n "$KEY_ID" ]] || { print_error "-g needs -i to pick a key"; exit 1; }
        PUBKEY="$(select_github_key "$GITHUB_USER" "$KEY_ID")" || exit 1
    fi
    KEY_LINE="$(resolve_pubkey "$PUBKEY")" || exit 1
fi


# Run

if [[ "$CHECK_ONLY" == "1" ]]; then
    if ! detect; then
        print_info "tailscale: not installed or not joined — would install and join"
        print_info "Changes needed — re-run without --check"
        exit 0
    fi
    step_check
    check_nopasswd
    if [[ "$CHANGES" == "1" ]]; then
        print_info "Changes needed — re-run without --check"
        exit 0
    fi
    print_info "No change needed — SSH is already reachable over the tailnet"
    if [[ "$PUBKEY_ONLY" == "1" ]]; then
        print_connect "$(sshd_value port)"
    else
        print_connect "22"
    fi
    exit 0
fi

should_run "install" && step_install
should_run "join" && step_join
if ! detect; then
    print_error "Not joined to a tailnet — run without skipping install/join"
    exit 1
fi
step_check
check_nopasswd

if [[ "$PUBKEY_ONLY" == "1" ]]; then
    [[ -n "$KEY_LINE" ]] && should_run "keys" && step_keys
    should_run "auth"     && step_auth
    should_run "listen"   && step_listen
    should_run "firewall" && step_firewall
else
    should_run "tailscale-ssh" && step_tailscale_ssh
    should_run "password-off"  && step_password_off
fi
should_run "verify" && step_verify

# SSH is already set up by now, so a failure here only costs passwordless sudo.
if [[ "$NOPASSWD" == "1" ]] && should_run "nopasswd"; then
    step_nopasswd || {
        print_error "nopasswd: not set for $ADMIN_USER — SSH setup above is complete"
        exit 1
    }
fi

print_info "Done"
