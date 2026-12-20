#!/bin/bash
# Run on the guac box to remove a client added by add-host.sh, with the
# same --mode. tailnet: deletes its Guacamole connection. self-host: also
# deletes its relay VPS account (vps/deprovision-host.sh, over ssh) and its
# hosts.registry entry. cloudflare: also deletes its relay-NAME account on
# this srv box and its hosts.registry entry. Doesn't touch the client
# itself — turn its sharing and tunnel off there by hand.
set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SERVER_ROOT="$(dirname "$SCRIPT_DIR")"
readonly ENV_FILE="$SCRIPT_DIR/.env"
readonly REGISTRY_FILE="$SCRIPT_DIR/hosts.registry"
readonly BASE_PORT="20001"
source "$SERVER_ROOT/utils/sh/print.sh"
source "$SERVER_ROOT/utils/sh/guard.sh"
source "$SERVER_ROOT/utils/sh/tailscale.sh"
source "$SERVER_ROOT/utils/sh/vps_ssh.sh"
source "$SCRIPT_DIR/lib.sh"

MODE="self-host"
NAME=""
VPS_HOST=""
VPS_ID=""
ASSUME_YES="0"


# Usage

usage() {
    cat << 'USAGE'
Usage: sudo bash remove-host.sh --mode MODE --name NAME [options]

Required:
  --mode MODE       tailnet, self-host or cloudflare, as given to
                     add-host.sh; default self-host
  --name NAME       Host label, as given to add-host.sh

Optional (self-host):
  --vps-host HOST   VPS's Tailscale IP/hostname
  -i, --vps-id ID   VPS's <hostname-prefix>-<ip-suffix>, resolved via
                     'tailscale status' — alternative to --vps-host. If
                     neither is given, auto-resolves to the one tailnet
                     peer whose hostname contains "vps".
  -y, --yes         Don't prompt before removing anything
  -h, --help        Show this help and exit
USAGE
}

confirm() {
    local prompt="$1"
    [ "$ASSUME_YES" = "1" ] && return 0
    local reply
    read -rp "$prompt [y/N] " reply
    [[ "$reply" =~ ^[Yy]$ ]]
}


# Deletes NAME's Guacamole connection; its parameters and permissions
# cascade with it.
delete_connection() {
    if [ ! -f "$ENV_FILE" ]; then
        print_warn "$ENV_FILE not found — skipping the Guacamole connection"
        return
    fi
    print_info "Removing $NAME's Guacamole connection"
    docker compose -f "$SCRIPT_DIR/docker-compose.yml" --env-file "$ENV_FILE" \
        exec -T postgres psql -q -v ON_ERROR_STOP=1 -U guacamole_user -d guacamole_db \
        -v name="$NAME" << 'SQL'
DELETE FROM guacamole_connection WHERE connection_name = :'name';
SQL
}


# Flag parsing

while [ $# -gt 0 ]; do
    case "$1" in
        --mode) MODE="$2"; shift 2 ;;
        --name) NAME="$2"; shift 2 ;;
        --vps-host) VPS_HOST="$2"; shift 2 ;;
        -i|--vps-id) VPS_ID="$2"; shift 2 ;;
        -y|--yes) ASSUME_YES="1"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) print_error "Unknown flag: $1"; usage; exit 1 ;;
    esac
done

require_root || { usage; exit 1; }
case "$MODE" in
    self-host) require_guac_box || exit 1 ;;
    tailnet) srv_box_relay || require_user guac || exit 1 ;;
    cloudflare) require_srv_box || exit 1 ;;
    *) print_error "--mode must be tailnet, self-host or cloudflare"; exit 1 ;;
esac

if [ -z "$NAME" ]; then
    print_error "--name is required"
    usage
    exit 1
fi

if [[ "$MODE" == "tailnet" ]]; then
    if ! confirm "Remove the Guacamole connection '$NAME'?"; then
        print_warn "Aborted"
        exit 1
    fi
    delete_connection
    print_info "Done. '$NAME' removed. To stop sharing on the device:"
    print_info "grdctl rdp disable (GNOME), or sudo systemctl disable --now x11vnc"
    exit 0
fi

if [[ "$MODE" == "cloudflare" ]]; then
    if ! confirm "Remove '$NAME' (relay-$NAME and its Guacamole connection)?"; then
        print_warn "Aborted"
        exit 1
    fi
    delete_connection
    if id "relay-$NAME" &> /dev/null; then
        # The key goes first, so the client's tunnel can't reconnect while its
        # open session is ended — userdel refuses an account still in use
        rm -f "$(getent passwd "relay-$NAME" | cut -d: -f6)/.ssh/authorized_keys"
        pkill -u "relay-$NAME" || true
        for _ in $(seq 1 10); do
            pgrep -u "relay-$NAME" > /dev/null || break
            sleep 1
        done
        userdel -r "relay-$NAME" 2> /dev/null || userdel "relay-$NAME"
        print_info "Removed relay-$NAME"
    fi
    registry_remove "$NAME"
    print_info "Done. '$NAME' removed. On the client, disable its tunnel:"
    unit="cf-<rdp|vnc>-tunnel-$(srv_ssh_host | cut -d. -f1)"
    print_info "sudo systemctl disable --now $unit"
    exit 0
fi

PORT="$(registry_port_for "$NAME" || true)"
if [ -z "$PORT" ]; then
    print_error "'$NAME' isn't in $REGISTRY_FILE — nothing to remove"
    exit 1
fi

if [ -z "$VPS_HOST" ] && [ -n "$VPS_ID" ]; then
    VPS_HOST="$(resolve_tailscale_peer "$VPS_ID")" || exit 1
    print_info "Resolved --vps-id '$VPS_ID' to $VPS_HOST"
fi
if [ -z "$VPS_HOST" ]; then
    VPS_HOST="$(resolve_tailscale_peer vps)" || exit 1
    print_info "No --vps-host/--vps-id given — auto-resolved to the one tailnet peer matching 'vps': $VPS_HOST"
fi

confirm "Remove '$NAME' (port $PORT, VPS account host-$NAME, and its Guacamole connection)?" \
    || { print_warn "Aborted"; exit 1; }


# Run

ensure_vps_ssh_access "$VPS_HOST" || exit 1

print_info "Removing host-$NAME on $VPS_HOST via ssh"
ssh -o StrictHostKeyChecking=accept-new -i "$VPS_SSH_KEY" "tunnel@$VPS_HOST" \
    "sudo bash ~/server/vps/deprovision-host.sh --name '$NAME'"

delete_connection
registry_remove "$NAME"
print_info "Done. '$NAME' removed. On the client, disable its tunnel:"
print_info "sudo systemctl disable --now vps-rdp-tunnel (or vps-vnc-tunnel)"
