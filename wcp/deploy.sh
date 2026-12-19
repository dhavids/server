#!/bin/bash
# Run on the VPS (as the tunnel user), typically invoked remotely by
# the wcp-host box over its own SSH key — it already knows its own
# Tailscale IP, so it fills --host-ip itself rather than the VPS
# trying to resolve a peer by name:
#   ssh tunnel@<vps-tailscale-ip> \
#     "bash ~/server/wcp/deploy.sh -d example.com --host-ip $(tailscale ip -4)"
#
# Bundled copy for our own deployment — lives inside this repo
# (SERVER_ROOT resolves from this script's own location, same as
# vps/update.sh) rather than needing a --server-repo flag. The
# portable version shipped with the wcp repo itself (wcp/deploy.sh)
# is the same script with that flag added, for anyone deploying
# without this repo checked out at a known path.
#
# Writes wcp-host's cloudflared ingress fragment on the VPS (wcp-host
# runs on a different box, same as guac, so it can't write this
# fragment itself), routes DNS for the subdomain, then reconfigures
# the shared tunnel. Only needed for the subdomain deployment style —
# a tailnet-direct or raw-public-IP deployment never calls this.
set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SERVER_ROOT="$(dirname "$SCRIPT_DIR")"
readonly WCP_DIR="$SCRIPT_DIR"
readonly CF_ENV_FILE="$SERVER_ROOT/cloudflared/.env"
source "$SERVER_ROOT/utils/sh/print.sh"
source "$SERVER_ROOT/utils/sh/guard.sh"

DOMAIN=""
SUBDOMAIN="cp-test"
WCP_HOST=""
HOST_IP=""
PORT="8081"


# Usage

usage() {
    cat << 'USAGE'
Usage: sudo bash deploy.sh --host-ip IP [options]

Required:
  --host-ip IP            wcp-host's current Tailscale IP (tailscale ip -4)

Optional:
  -d, --domain DOMAIN     Base domain (derives SUBDOMAIN.DOMAIN). Defaults
                          to whatever derp/.env has cached, if not given.
  -s, --subdomain NAME    Subdomain prefix (default: cp-test)
  --host HOST             Override the derived SUBDOMAIN.DOMAIN entirely
  --port PORT             Port wcp-host listens on (default: 8081)
  -h, --help              Show this help and exit
USAGE
}


# Flag parsing

while [ $# -gt 0 ]; do
    case "$1" in
        -d|--domain) DOMAIN="$2"; shift 2 ;;
        -s|--subdomain) SUBDOMAIN="$2"; shift 2 ;;
        --host) WCP_HOST="$2"; shift 2 ;;
        --host-ip) HOST_IP="$2"; shift 2 ;;
        --port) PORT="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) print_error "unknown flag: $1"; usage; exit 1 ;;
    esac
done

require_root || { usage; exit 1; }
require_user tunnel || exit 1
require_hardened || exit 1

if [ -z "$HOST_IP" ]; then
    print_error "--host-ip is required"
    exit 1
fi

if [ -z "$DOMAIN" ] && [ -f "$SERVER_ROOT/derp/.env" ]; then
    DOMAIN="$(grep '^DOMAIN=' "$SERVER_ROOT/derp/.env" | cut -d= -f2- | tr -d '"')"
    [ -n "$DOMAIN" ] && print_info "using cached DOMAIN=$DOMAIN from derp/.env"
fi

if [ -z "$WCP_HOST" ]; then
    if [ -z "$DOMAIN" ]; then
        print_error "--domain (or --host) is required (nothing cached at derp/.env)"
        exit 1
    fi
    WCP_HOST="${SUBDOMAIN}.${DOMAIN}"
fi

if [ ! -f "$CF_ENV_FILE" ]; then
    print_error "no $CF_ENV_FILE yet -- run derp/setup.sh --prepare first"
    exit 1
fi
CF_TUNNEL_NAME="$(grep '^CF_TUNNEL_NAME=' "$CF_ENV_FILE" | cut -d= -f2- | tr -d '"')"


# Run

mkdir -p "$WCP_DIR"
# Named per subdomain, not a single fixed file -- lets more than one
# wcp-host (e.g. a staging box and the real one) be routed at once.
FRAGMENT_FILE="$WCP_DIR/cloudflared.ingress.$SUBDOMAIN.yml"
cat > "$FRAGMENT_FILE" << FRAGMENT
  - hostname: $WCP_HOST
    service: http://$HOST_IP:$PORT
FRAGMENT
print_info "wrote $FRAGMENT_FILE ($WCP_HOST -> $HOST_IP:$PORT)"

print_info "routing DNS for $WCP_HOST to tunnel '$CF_TUNNEL_NAME'"
cloudflared tunnel route dns --overwrite-dns "$CF_TUNNEL_NAME" "$WCP_HOST"

bash "$SERVER_ROOT/cloudflared/reconfigure.sh"

print_info "done. wcp-host should be reachable at https://$WCP_HOST once DNS propagates."
