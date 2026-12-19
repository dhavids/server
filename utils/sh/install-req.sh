#!/bin/bash
# Ensures each named requirement is in place, via server/utils/conf/<name>.conf.
# Each conf defines an ensure() function; this sources it in a subshell and
# calls it, so successive requirements' ensure() definitions never collide.
# Confs that act on an account (docker group, sudo-nopasswd) read REQ_USER.
#
# Usage: sudo bash install-req.sh [--user NAME] <name> [<name> ...]
#   e.g. sudo bash install-req.sh docker cloudflared
set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SERVER_ROOT="$(dirname "$(dirname "$SCRIPT_DIR")")"
readonly CONF_DIR="$SERVER_ROOT/utils/conf"
source "$SCRIPT_DIR/print.sh"
source "$SCRIPT_DIR/guard.sh"

REQ_USER="${SUDO_USER:-}"
NAMES=()


# Usage

usage() {
    cat << 'USAGE'
Usage: sudo bash install-req.sh [--user NAME] <name> [<name> ...]

Each <name> must have server/utils/conf/<name>.conf defining an ensure()
function. Example: sudo bash install-req.sh docker cloudflared

Optional:
  -u, --user NAME  Account for confs that act on one: docker (group
                   membership) and sudo-nopasswd (default: whoever ran sudo)
  -h, --help       Show this help and exit
USAGE
}


# Helpers

ensure_requirement() {
    local name="$1"
    local conf="$CONF_DIR/$name.conf"
    if [[ ! -f "$conf" ]]; then
        print_error "No $conf found"
        exit 1
    fi
    print_info "Checking requirement: $name"
    ( source "$conf"; ensure )
}


# Flag parsing

while [[ $# -gt 0 ]]; do
    case "$1" in
        -u|--user) REQ_USER="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        -*) print_error "Unknown flag: $1"; usage; exit 1 ;;
        *) NAMES+=("$1"); shift ;;
    esac
done
if [[ "${#NAMES[@]}" -eq 0 ]]; then
    usage
    exit 0
fi
export REQ_USER

require_root || { usage; exit 1; }


# Run

for name in "${NAMES[@]}"; do
    ensure_requirement "$name"
done

print_info "Done — all requirements satisfied: ${NAMES[*]}"
