#!/bin/bash
# Run on a client (the machine whose screen you want to see), as a normal
# sudo user. Three modes:
#   1. --print-key [--protocol vnc|rdp]: decides the protocol (default
#      vnc), checks it's actually usable here, generates this client's
#      dedicated keypair, records the choice, and prints the pubkey to
#      hand to guac/add-host.sh --pubkey --protocol <same> (run on the
#      guac-host).
#   2. --set-password PASS: records this client's VNC password — what
#      --print-key hands to add-host.sh --vnc-password. Doesn't touch any
#      running x11vnc; re-run the finalize command (mode 3) to actually
#      apply it there. Also how to bring an x11vnc that predates this
#      script, or that client.sh only reused rather than installed, under
#      the same tracking.
#   3. The default run: installs that protocol's server (x11vnc or xrdp)
#      if missing, and a systemd service that keeps a reverse tunnel
#      open, forwarding its port to the port guac/add-host.sh assigned on
#      the relay. Needs --relay-host, --bind-host, --relay-user, and
#      --port from that script's output. With --mode cloudflare the relay
#      is a srv box's relay sshd, reached through cloudflared access ssh.
#      Reads the protocol phase 1 recorded — not asked again, so it can't
#      drift from what was actually checked/keyed.
#
# VNC vs RDP: Guacamole has no native X11-forwarding support, only VNC,
# RDP, SSH, Telnet, and Kubernetes. VNC (x11vnc) attaches to the client's
# own live X session (not a fresh one) — only works under a real Xorg
# session, not Wayland (checked at --print-key time, before anything else
# happens). RDP (xrdp) spins up its own session instead, works under
# either, at the cost of not being the desktop you're already looking at.
#
# Two different VPS addresses are needed, not one — this client has no
# Tailscale, so it can only reach the VPS's public IP for the SSH
# connection itself (--vps-ssh-host). But the forwarded port's bind
# address is restricted server-side (provision-host.sh's `permitlisten`)
# to the VPS's Tailscale IP (--vps-bind-host) — that's what lets
# Guacamole, on the guac-host, reach it over the tailnet, and what the -R
# argument must request to be accepted at all.
set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SERVER_ROOT="$(dirname "$SCRIPT_DIR")"
readonly KEY_PATH="$HOME/.ssh/vps_tunnel_ed25519"
readonly PROTOCOL_FILE="$HOME/.ssh/vps_tunnel_protocol"
readonly VNC_PASSWORD_FILE="$HOME/.ssh/vps_tunnel_vnc_password"
readonly VNC_AUTH_FILE="$HOME/.vnc/vps_tunnel_passwd"
readonly RDP_PASSWORD_FILE="$HOME/.ssh/guac_rdp_password"
readonly RDP_USER="guac"
source "$SERVER_ROOT/utils/sh/print.sh"

VPS_SSH_HOST=""
VPS_BIND_HOST=""
VPS_USER=""
VPS_SSH_PORT="22"
PORT=""
LOCAL_PORT=""
PROTOCOL="vnc"
PROTOCOL_GIVEN=""
PRINT_KEY=""
SET_PASSWORD=""
SHARE=""
MODE=""


# Usage

usage() {
    cat << 'USAGE'
Usage: bash client.sh --share --mode tailnet|cloudflare|self-host [--protocol vnc|rdp]
       bash client.sh --print-key [--protocol vnc|rdp]
       bash client.sh --set-password PASS
       bash client.sh [--mode cloudflare] --relay-host HOST --bind-host HOST \
           --relay-user USER --port PORT [options]

--share: turns on this desktop's remote-desktop server (GNOME Remote
Desktop for rdp, x11vnc for vnc; whatever already listens on 3389/5900 is
reused) and prints the add-host.sh command to run on the guac box. The
mode picks the route: tailnet (guac connects straight to this device over
Tailscale), self-host (a reverse tunnel to a relay VPS) or cloudflare (a
reverse tunnel to the guac box's own relay sshd, through its cloudflared
tunnel). For the last two it prints the key too; then run the finalize
command add-host.sh prints. Without --protocol, picks rdp on Wayland and
vnc on Xorg.

--print-key: checks --protocol is usable here, generates (if needed) this
client's keypair, records the protocol choice, and prints the public half
— paste it into guac/add-host.sh's --pubkey (and --protocol, to match) on
the guac-host, which assigns --port and --relay-user and prints the
--relay-host/--bind-host to use here.

Once you have those, run again without --print-key to install that
protocol's server and the reverse tunnel. The protocol itself isn't
re-specified here — it's whatever --print-key already decided.

--set-password: stores PASS as this client's recorded VNC password (what
--print-key hands to add-host.sh --vnc-password). Doesn't touch any
running x11vnc — re-run without --print-key/--set-password to apply it to
one client.sh installed. To bring an already-running x11vnc (set up
before this existed, or outside client.sh entirely) under the same
--print-key-reprintable tracking, pass its actual current password here.

Required (all printed by add-host.sh; the --vps-* names still work):
  --relay-host HOST     The relay's public IP or name, to SSH to — the
                        VPS (self-host) or the box's ssh hostname
                        (cloudflare)
  --bind-host HOST      The address the forwarded port binds on the
                        relay, the only one its account allows: the VPS's
                        Tailscale IP, or guac's network gateway on the box
  --relay-user USER     This client's relay account (host-NAME, relay-NAME)
  --port PORT           This client's assigned forwarded port

Optional:
  --mode MODE           self-host (default) or cloudflare
  --protocol vnc|rdp   Only meaningful with --print-key (default: vnc)
  --vps-ssh-port N     VPS's SSH port (default: 22)
  --local-port N       Local server port (default: 5900 for vnc, 3389 for rdp)
  -h, --help           Show this help and exit
USAGE
}


# Helpers

# Prints this user's active graphical session type: wayland, x11 or nothing.
session_type() {
    local id type
    for id in $(loginctl list-sessions --no-legend 2> /dev/null | awk '{print $1}'); do
        [[ "$(loginctl show-session "$id" -p Name --value)" == "$(whoami)" ]] || continue
        [[ "$(loginctl show-session "$id" -p Active --value)" == "yes" ]] || continue
        type="$(loginctl show-session "$id" -p Type --value)"
        case "$type" in wayland|x11) echo "$type"; return ;; esac
    done
}

# Succeeds if something on this box listens on TCP port $1.
listening() {
    grep -q ":$1 " <<< "$(ss -tln 2> /dev/null)"
}

# Succeeds if GDM logs this user in automatically at boot.
auto_login() {
    local conf
    for conf in /etc/gdm3/custom.conf /etc/gdm/custom.conf; do
        [[ -r "$conf" ]] || continue
        grep -qiE '^\s*AutomaticLoginEnable\s*=\s*true' "$conf" || continue
        grep -qE "^\s*AutomaticLogin\s*=\s*$(whoami)\s*$" "$conf" && return 0
    done
    return 1
}

# Installs x11vnc if missing and runs it as a service on $LOCAL_PORT.
start_x11vnc() {
    if ! command -v x11vnc &> /dev/null; then
        sudo apt-get update
        sudo apt-get install -y x11vnc
    fi
    if [ ! -f "$VNC_PASSWORD_FILE" ]; then
        openssl rand -hex 8 > "$VNC_PASSWORD_FILE"
        chmod 600 "$VNC_PASSWORD_FILE"
        print_info "No VNC password on record — generated one. Guacamole only gets it"
        print_info "from add-host.sh --vnc-password $(cat "$VNC_PASSWORD_FILE")"
    fi
    mkdir -p "$(dirname "$VNC_AUTH_FILE")"
    x11vnc -storepasswd "$(cat "$VNC_PASSWORD_FILE")" "$VNC_AUTH_FILE" &> /dev/null
    # -noxdamage: XDAMAGE-based screen grabs crash (BadMatch) under some
    # compositing window managers; x11vnc falls back to plain polling without it.
    sudo tee /etc/systemd/system/x11vnc.service > /dev/null << SERVICE
[Unit]
Description=x11vnc, serving this user's live X session
After=graphical.target

[Service]
Environment=DISPLAY=:0
Environment=XAUTHORITY=$HOME/.Xauthority
ExecStart=/usr/bin/x11vnc -display :0 -auth $HOME/.Xauthority -rfbport $LOCAL_PORT \\
    -forever -shared -noxdamage -rfbauth $VNC_AUTH_FILE
Restart=always
RestartSec=5
User=$(whoami)

[Install]
WantedBy=multi-user.target
SERVICE
    sudo systemctl daemon-reload
    sudo systemctl enable x11vnc
    sudo systemctl restart x11vnc
}

# Turns on GNOME Remote Desktop's RDP sharing of this desktop, with a
# self-signed certificate and the $RDP_USER login from $RDP_PASSWORD_FILE.
start_gnome_rdp() {
    local dir="$HOME/.local/share/gnome-remote-desktop"
    export XDG_RUNTIME_DIR="/run/user/$(id -u)"
    export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"

    mkdir -p "$dir"
    if [[ ! -f "$dir/rdp-tls.key" ]]; then
        openssl req -new -newkey rsa:4096 -days 3650 -nodes -x509 \
            -subj "/CN=$(hostname)" -keyout "$dir/rdp-tls.key" -out "$dir/rdp-tls.crt" \
            &> /dev/null
    fi
    # grdctl checks the pair as each half is set, so the first one complains
    grdctl rdp set-tls-key "$dir/rdp-tls.key" &> /dev/null
    grdctl rdp set-tls-cert "$dir/rdp-tls.crt" &> /dev/null

    if [[ ! -f "$RDP_PASSWORD_FILE" ]]; then
        openssl rand -hex 8 > "$RDP_PASSWORD_FILE"
        chmod 600 "$RDP_PASSWORD_FILE"
    fi
    print_info "Saving the RDP login — if this screen asks to unlock the keyring, do so"
    if ! timeout 120 grdctl rdp set-credentials "$RDP_USER" \
        "$(cat "$RDP_PASSWORD_FILE")"; then
        print_error "Couldn't save the RDP login (keyring locked?) — unlock it and re-run"
        exit 1
    fi
    grdctl rdp disable-view-only
    grdctl rdp enable
    systemctl --user enable --now gnome-remote-desktop.service
    print_info "GNOME Remote Desktop is sharing this desktop on port 3389"
    # The RDP login is kept in the keyring, which only a typed password unlocks
    if auto_login; then
        print_warn "This desktop logs in automatically: unless its default keyring"
        print_warn "has a blank password, it stays locked after a reboot and RDP"
        print_warn "refuses every login."
        print_hint "To blank it: Passwords and Keys > right-click the default keyring >"
        print_hint "Change Password, enter the current one, leave the new one empty."
    fi
}


# Flag parsing

while [ $# -gt 0 ]; do
    case "$1" in
        --share) SHARE="1"; shift ;;
        --mode) MODE="$2"; shift 2 ;;
        --print-key) PRINT_KEY="1"; shift ;;
        --set-password) SET_PASSWORD="$2"; shift 2 ;;
        --protocol) PROTOCOL="$2"; PROTOCOL_GIVEN="1"; shift 2 ;;
        --relay-host|--vps-ssh-host) VPS_SSH_HOST="$2"; shift 2 ;;
        --bind-host|--vps-bind-host) VPS_BIND_HOST="$2"; shift 2 ;;
        --relay-user|--vps-user) VPS_USER="$2"; shift 2 ;;
        --vps-ssh-port) VPS_SSH_PORT="$2"; shift 2 ;;
        --port) PORT="$2"; shift 2 ;;
        --local-port) LOCAL_PORT="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) print_error "Unknown flag: $1"; usage; exit 1 ;;
    esac
done

if [ "$PROTOCOL" != "vnc" ] && [ "$PROTOCOL" != "rdp" ]; then
    print_error "--protocol must be vnc or rdp (got: $PROTOCOL)"
    exit 1
fi


# Run

if [ -n "$SET_PASSWORD" ]; then
    if [ -f "$PROTOCOL_FILE" ] && [ "$(cat "$PROTOCOL_FILE")" != "vnc" ]; then
        print_error "This client is set up for rdp, not vnc — --set-password only applies to vnc"
        exit 1
    fi
    echo "$SET_PASSWORD" > "$VNC_PASSWORD_FILE"
    chmod 600 "$VNC_PASSWORD_FILE"
    print_info "Stored the VNC password at $VNC_PASSWORD_FILE"
    print_info "Doesn't touch any running x11vnc — re-run the finalize command to apply it there, and --print-key for the updated --vnc-password flag"
    exit 0
fi

if [[ -n "$SHARE" ]]; then
    case "$MODE" in
        tailnet|self-host|cloudflare) ;;
        *) print_error "--share needs --mode tailnet, cloudflare or self-host"; exit 1 ;;
    esac
    if [[ "$MODE" == "tailnet" ]] && ! tailscale ip -4 &> /dev/null; then
        print_error "Not on a tailnet — install Tailscale, run 'sudo tailscale up' first"
        exit 1
    fi

    # Without --protocol: whatever already listens wins, then the session decides
    if [[ -z "$PROTOCOL_GIVEN" ]]; then
        if listening 3389; then
            PROTOCOL="rdp"
        elif listening 5900; then
            PROTOCOL="vnc"
        elif [[ "$(session_type)" == "x11" ]]; then
            PROTOCOL="vnc"
        else
            PROTOCOL="rdp"
        fi
    fi
    if [[ "$PROTOCOL" == "vnc" ]]; then
        LOCAL_PORT="${LOCAL_PORT:-5900}"
    else
        LOCAL_PORT="${LOCAL_PORT:-3389}"
    fi

    SHARE_FLAGS=""
    if [[ "$PROTOCOL" == "rdp" ]]; then
        # Another RDP server (xrdp, ...) is reused; GNOME Remote Desktop is (re)set
        owner="$(ss -tlnp 2> /dev/null | grep ":$LOCAL_PORT " || true)"
        if listening "$LOCAL_PORT" && [[ "$owner" != *gnome-remote* ]]; then
            print_info "Port $LOCAL_PORT already serves RDP — reusing it"
            SHARE_FLAGS=" --rdp-user <its user> --rdp-password <its password>"
        else
            command -v grdctl &> /dev/null || {
                print_error "rdp needs GNOME Remote Desktop (gnome-remote-desktop)"
                exit 1
            }
            start_gnome_rdp
            SHARE_FLAGS=" --rdp-user $RDP_USER --rdp-password $(cat "$RDP_PASSWORD_FILE")"
        fi
    elif listening "$LOCAL_PORT"; then
        print_info "Port $LOCAL_PORT already serves VNC — reusing it"
        # Our password only fits an x11vnc started by client.sh (its -rfbauth)
        x11vnc_args="$(ps -C x11vnc -o args= 2> /dev/null || true)"
        if [[ -f "$VNC_PASSWORD_FILE" \
            && "$x11vnc_args" == *"-rfbauth $VNC_AUTH_FILE"* ]]; then
            SHARE_FLAGS=" --vnc-password $(cat "$VNC_PASSWORD_FILE")"
        else
            print_warn "client.sh didn't start this VNC server — fill in its password"
            SHARE_FLAGS=" --vnc-password <its password>"
        fi
    else
        [[ "$(session_type)" == "x11" ]] || {
            print_error "vnc needs an Xorg session (x11vnc can't share Wayland) — use rdp"
            exit 1
        }
        if [[ ! -f "$VNC_PASSWORD_FILE" ]]; then
            openssl rand -hex 8 > "$VNC_PASSWORD_FILE"
            chmod 600 "$VNC_PASSWORD_FILE"
        fi
        start_x11vnc
        SHARE_FLAGS=" --vnc-password $(cat "$VNC_PASSWORD_FILE")"
    fi

    if [[ "$MODE" == "tailnet" ]]; then
        cat << CMD

On the guac box, run:

sudo bash guac/add-host.sh --mode tailnet --name $(hostname) \\
    --protocol $PROTOCOL$SHARE_FLAGS
CMD
        exit 0
    fi
    # self-host, cloudflare: the key and add-host.sh command come from --print-key
    PRINT_KEY="1"
    PROTOCOL_GIVEN="1"
fi

command -v ssh-keygen &> /dev/null || { sudo apt-get update; sudo apt-get install -y openssh-client; }

if [ -n "$PRINT_KEY" ]; then
    # No --protocol given: reuse whatever was already decided, not the
    # vnc default — re-running --print-key should just reprint what's
    # saved, never silently redecide it.
    if [ -z "$PROTOCOL_GIVEN" ] && [ -f "$PROTOCOL_FILE" ]; then
        PROTOCOL="$(cat "$PROTOCOL_FILE")"
    fi

    if [ ! -f "$KEY_PATH" ]; then
        ssh-keygen -t ed25519 -N '' -f "$KEY_PATH" -C "$(hostname)->vps $PROTOCOL tunnel" &> /dev/null
        print_info "Generated a new SSH key at $KEY_PATH"
    fi
    echo "$PROTOCOL" > "$PROTOCOL_FILE"

    EXTRA_FLAGS=""
    if [[ -n "$SHARE" ]]; then
        # --share already found the login of the server it set up or reused
        EXTRA_FLAGS="$SHARE_FLAGS"
    elif [ "$PROTOCOL" = "vnc" ]; then
        if [ ! -f "$VNC_PASSWORD_FILE" ]; then
            if [ "$(session_type)" != "x11" ]; then
                print_error "--protocol vnc needs a real X11 session (x11vnc can't capture Wayland/XWayland)."
                print_error "Current session type: $(session_type || true)."
                print_error "Either switch this session to Xorg (log out, pick 'Ubuntu on Xorg' at the"
                print_error "login screen, or set WaylandEnable=false in /etc/gdm3/custom.conf), or"
                print_error "re-run with --protocol rdp instead."
                exit 1
            fi
            openssl rand -hex 8 > "$VNC_PASSWORD_FILE"
            chmod 600 "$VNC_PASSWORD_FILE"
            print_info "Generated a VNC password at $VNC_PASSWORD_FILE"
        fi
        EXTRA_FLAGS=" --vnc-password $(cat "$VNC_PASSWORD_FILE")"
    elif [[ -f "$RDP_PASSWORD_FILE" ]]; then
        EXTRA_FLAGS=" --rdp-user $RDP_USER --rdp-password $(cat "$RDP_PASSWORD_FILE")"
    fi

    HINT=""
    if [[ "${MODE:-self-host}" == "self-host" ]]; then
        HINT=" (add --vps-host HOST where there is no srv/.env)"
    fi
    cat << KEY
On the guac box, run$HINT:

sudo bash guac/add-host.sh --mode ${MODE:-self-host} --name $(hostname) \\
    --pubkey "$(cat "$KEY_PATH.pub")" --protocol $PROTOCOL$EXTRA_FLAGS
KEY
    exit 0
fi

if [ ! -f "$PROTOCOL_FILE" ]; then
    print_error "No recorded protocol — run --print-key first."
    exit 1
fi
PROTOCOL="$(cat "$PROTOCOL_FILE")"

if [ -z "$LOCAL_PORT" ]; then
    [ "$PROTOCOL" = "vnc" ] && LOCAL_PORT="5900" || LOCAL_PORT="3389"
fi

if [ -z "$VPS_SSH_HOST" ] || [ -z "$VPS_BIND_HOST" ] || [ -z "$VPS_USER" ] || [ -z "$PORT" ]; then
    print_error "--relay-host, --bind-host, --relay-user and --port are all required"
    print_hint "add-host.sh prints them, after --share or --print-key"
    exit 1
fi

TUNNEL_UNIT="vps-$PROTOCOL-tunnel"
PROXY=""
case "${MODE:-self-host}" in
    self-host) ;;
    cloudflare)
        # One tunnel per box, so a device can be on more than one guac box
        TUNNEL_UNIT="cf-$PROTOCOL-tunnel-${VPS_SSH_HOST%%.*}"
        # A tunnel set up before that keeps its name, rather than doubling up
        old_unit="/etc/systemd/system/cf-$PROTOCOL-tunnel.service"
        if grep -qsF "@$VPS_SSH_HOST " "$old_unit"; then
            TUNNEL_UNIT="cf-$PROTOCOL-tunnel"
        fi
        command -v cloudflared &> /dev/null \
            || sudo bash "$SERVER_ROOT/utils/sh/install-req.sh" cloudflared
        PROXY="$(command -v cloudflared) access ssh --hostname %h"
        ;;
    *) print_error "--mode must be self-host or cloudflare here"; exit 1 ;;
esac
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)
[[ -n "$PROXY" ]] && SSH_OPTS+=(-o "ProxyCommand=$PROXY")

if ! ssh "${SSH_OPTS[@]}" -p "$VPS_SSH_PORT" -i "$KEY_PATH" \
    "$VPS_USER@$VPS_SSH_HOST" "echo ok" &> /dev/null; then
    print_error "$VPS_USER@$VPS_SSH_HOST doesn't accept this key yet. Run --print-key and give it to guac/add-host.sh first."
    exit 1
fi
print_info "SSH to $VPS_USER@$VPS_SSH_HOST confirmed"

readonly CURRENT_USER="$(whoami)"

command -v autossh &> /dev/null || { sudo apt-get update; sudo apt-get install -y autossh; }

# Already something on the target local port: reuse it, don't touch any
# existing server/service — could be another tool's x11vnc/xrdp already
# serving this same desktop, and overwriting its unit could restart it.
if listening "$LOCAL_PORT"; then
    print_info "Something's already listening on 127.0.0.1:$LOCAL_PORT — reusing it, not installing/starting $PROTOCOL's server"
elif [ "$PROTOCOL" = "vnc" ]; then
    start_x11vnc
else
    command -v xrdp &> /dev/null || { sudo apt-get update; sudo apt-get install -y xrdp; }
    sudo systemctl enable --now xrdp
fi

# No Requires= on the server unit: caused a systemd ordering cycle, and isn't needed.
sudo tee "/etc/systemd/system/$TUNNEL_UNIT.service" > /dev/null << SERVICE
[Unit]
Description=Reverse $PROTOCOL tunnel to the guac relay at $VPS_SSH_HOST
After=network-online.target

[Service]
ExecStart=/usr/bin/autossh -M 0 -N \
  -R $VPS_BIND_HOST:$PORT:127.0.0.1:$LOCAL_PORT \
  -p $VPS_SSH_PORT -i $KEY_PATH $VPS_USER@$VPS_SSH_HOST \
  -o "ExitOnForwardFailure=yes" -o "ServerAliveInterval=30" -o "ServerAliveCountMax=3" \
  -o "StrictHostKeyChecking=accept-new"$(
    # %% is systemd's escape for the % that ssh expands to the host
    [[ -n "$PROXY" ]] && printf ' -o "ProxyCommand=%s"' "${PROXY//%/%%}")
Restart=always
RestartSec=5
User=$CURRENT_USER

[Install]
WantedBy=multi-user.target
SERVICE

sudo systemctl daemon-reload
sudo systemctl enable --now "$TUNNEL_UNIT"
print_info "Done. Check with: sudo systemctl status $TUNNEL_UNIT"
print_info "On the relay: ss -tln | grep $PORT (should be bound to $VPS_BIND_HOST)"
