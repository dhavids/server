#!/bin/bash
# Run on the guac box, once per client, with the command client.sh --share
# prints. --mode picks the route. tailnet: finds the device on the tailnet
# by its exact name and adds (or updates) a connection straight to its
# tailnet IP. self-host: allocates a unique forwarded port, provisions a
# restricted account on the relay VPS (vps/provision-host.sh, over ssh) and
# adds the connection through it; the client then needs the client.sh
# command this prints. cloudflare: on a srv box, makes a relay-NAME account
# on its relay sshd (behind the tunnel's ssh hostname) that may only open
# one reverse forward on guac's network gateway, and adds the connection
# there; the client then needs the client.sh command this prints.
set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SERVER_ROOT="$(dirname "$SCRIPT_DIR")"
readonly ENV_FILE="$SCRIPT_DIR/.env"
readonly REGISTRY_FILE="$SCRIPT_DIR/hosts.registry"
readonly BASE_PORT="20001"
readonly RELAY_GROUP="guac-relay"
source "$SERVER_ROOT/utils/sh/print.sh"
source "$SERVER_ROOT/utils/sh/guard.sh"
source "$SERVER_ROOT/utils/sh/tailscale.sh"
source "$SERVER_ROOT/utils/sh/vps_ssh.sh"
source "$SCRIPT_DIR/lib.sh"

MODE="self-host"
NAME=""
PUBKEY=""
RDP_USER=""
RDP_PASSWORD=""
PROTOCOL="vnc"
VNC_PASSWORD=""
VPS_HOST=""
VPS_ID=""
VPS_PUBLIC_HOST=""
FORCE=""
PORT_OVERRIDE=""


# Usage

usage() {
    cat << 'USAGE'
Usage: sudo bash add-host.sh --mode tailnet --name NAME [options]
       sudo bash add-host.sh --mode self-host --name NAME --pubkey KEY [options]
       sudo bash add-host.sh --mode cloudflare --name NAME --pubkey KEY [options]

client.sh --share prints the exact command to run here.

Required:
  --mode MODE       tailnet, self-host or cloudflare; default self-host
  --name NAME       Host label (letters, digits, dashes/underscores only) —
                     shown as the Guacamole connection name. With tailnet,
                     also the device's exact tailnet name
  --pubkey KEY      self-host and cloudflare: the host's SSH public
                     key — a file path, or its literal content

Optional:
  --rdp-user USER       RDP login stored in the connection (rdp only)
  --rdp-password PASS   RDP password stored in the connection (rdp only)
  --protocol vnc|rdp    Must match what client.sh --print-key decided
                         (default: vnc)
  --vnc-password PASS   Sets/updates this VNC host's Guacamole password
                         param (client.sh --print-key prints one to use
                         here; vnc only)
  --vps-host HOST       VPS's Tailscale IP/hostname — reached from here,
                         and the bind address the host's forwarded port
                         gets restricted to (so only the guac-host can reach it).
                         On a srv box, defaults to VPS_HOST in srv/.env
  -i, --vps-id ID       VPS's <hostname-prefix>-<ip-suffix>, resolved via
                         'tailscale status' — alternative to --vps-host. If
                         neither is given, auto-resolves to the one tailnet
                         peer whose hostname contains "vps".
  --vps-public-host IP  VPS's public IP/hostname, for the host to use (it
                         has no Tailscale, so --vps-host isn't reachable
                         from it). Auto-detected via the VPS's own
                         'curl ifconfig.me' if not given.
  -f, --force           Rotate NAME's VPS key even if this guac-host
                         already has its Guacamole connection (does not
                         duplicate the connection)
  --port PORT           tailnet: the device's port (default 3389 rdp, 5900
                         vnc). self-host: pin the forwarded port instead of
                         auto-assigning —
                         for registering the same already-provisioned NAME
                         on a second, independent guac-host, pointed at the
                         same VPS account/port the first one already uses
  -h, --help            Show this help and exit
USAGE
}

# Prints phase c's exact command, copy-pasteable as-is.
print_finalize_cmd() {
    cat << CMD
On the client, run:

bash guac/client.sh --vps-ssh-host $VPS_PUBLIC_HOST --vps-bind-host $VPS_BIND_HOST \
    --vps-user host-$NAME --port $PORT
CMD
}

# Whether NAME already has a connection on THIS guac-host's Guacamole —
# separate from whether the VPS account exists, since a second guac-host
# can share that account while still needing its own connection row here.
guac_connection_exists() {
    local count
    count="$(PGPASSWORD="$POSTGRES_PASSWORD" docker compose -f "$SCRIPT_DIR/docker-compose.yml" --env-file "$ENV_FILE" \
        exec -T postgres psql -t -A -v ON_ERROR_STOP=1 -U guacamole_user -d guacamole_db \
        -v name="$1" << 'SQL'
SELECT count(*) FROM guacamole_connection WHERE connection_name = :'name';
SQL
)"
    [ "$(echo "$count" | tr -d '[:space:]')" != "0" ]
}

# Sets/replaces NAME's Guacamole 'password' param. Assumes ENV_FILE is sourced.
update_vnc_password() {
    print_info "Updating $NAME's VNC password in Guacamole"
    PGPASSWORD="$POSTGRES_PASSWORD" docker compose -f "$SCRIPT_DIR/docker-compose.yml" --env-file "$ENV_FILE" \
        exec -T postgres psql -v ON_ERROR_STOP=1 -U guacamole_user -d guacamole_db \
        -v name="$NAME" -v vncpass="$VNC_PASSWORD" << 'SQL'
DELETE FROM guacamole_connection_parameter
WHERE parameter_name = 'password'
  AND connection_id = (SELECT connection_id FROM guacamole_connection WHERE connection_name = :'name');
INSERT INTO guacamole_connection_parameter (connection_id, parameter_name, parameter_value)
SELECT connection_id, 'password', :'vncpass'
FROM guacamole_connection WHERE connection_name = :'name';
SQL
}


# Finds NAME on the tailnet and adds its connection straight to that IP.
add_tailnet_device() {
    local ip port

    # The peer named exactly NAME, never one that only contains it
    ip="$(tailscale status --json | python3 -c '
import json, sys
name = sys.argv[1].lower()
for peer in (json.load(sys.stdin).get("Peer") or {}).values():
    label = peer.get("DNSName", "").split(".")[0].lower()
    if name in (peer.get("HostName", "").lower(), label):
        print(next(ip for ip in peer["TailscaleIPs"] if "." in ip))
        sys.exit(0)
sys.exit(1)' "$NAME")" || {
        print_error "No tailnet device named exactly '$NAME' — check 'tailscale status'"
        exit 1
    }
    port="${PORT_OVERRIDE:-}"
    [[ -z "$port" && "$PROTOCOL" == "rdp" ]] && port="3389"
    [[ -z "$port" ]] && port="5900"

    if ! docker compose -f "$SCRIPT_DIR/docker-compose.yml" --env-file "$ENV_FILE" \
        exec -T guacd nc -z -w 3 "$ip" "$port"; then
        print_error "guacd can't reach $NAME at $ip:$port — is its $PROTOCOL server on?"
        exit 1
    fi
    upsert_connection "$ip" "$port"
}

# Adds a relay-NAME account on the srv box's relay sshd, allowed only to
# bind PORT on guac's network gateway, and NAME's connection to that port.
add_cloudflare_device() {
    local user="relay-$NAME" guacd bind port home

    if ! systemctl is-active --quiet sshd-relay; then
        print_error "No relay sshd here — run: sudo bash srv/setup.sh \
--only relay,tunnel"
        exit 1
    fi
    # The gateway is this box's side of guac's network, so guacd reaches it
    guacd="$(docker compose -f "$SCRIPT_DIR/docker-compose.yml" --env-file "$ENV_FILE" \
        ps -q guacd)"
    bind="$(docker inspect -f \
        '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' "$guacd")"
    port="$(registry_port_for "$NAME" || next_free_port)"
    registry_remove "$NAME"
    echo "$NAME $port" >> "$REGISTRY_FILE"

    getent group "$RELAY_GROUP" &> /dev/null || groupadd "$RELAY_GROUP"
    if ! id "$user" &> /dev/null; then
        # Not nologin: sshd runs the key's command= through the account's shell
        useradd -m -s /bin/sh -G "$RELAY_GROUP" "$user"
        print_info "Created $user"
    fi
    home="$(getent passwd "$user" | cut -d: -f6)"
    mkdir -p "$home/.ssh"
    # Not restrict: it turns forwarding off, which permitlisten can't undo
    echo "command=\"/bin/true\",no-pty,no-X11-forwarding,no-agent-forwarding,\
no-user-rc,permitlisten=\"$bind:$port\" $PUBKEY" > "$home/.ssh/authorized_keys"
    chmod 700 "$home/.ssh"
    chmod 600 "$home/.ssh/authorized_keys"
    chown -R "$user:$user" "$home/.ssh"
    print_info "$user may only bind $bind:$port"

    upsert_connection "$bind" "$port"
    cat << CMD

On the client, run:

bash guac/client.sh --mode cloudflare --relay-host $(srv_ssh_host) \\
    --bind-host $bind --relay-user $user --port $port
CMD
}

# Adds NAME's connection to HOST:PORT, or updates it in place (protocol,
# address, login), keeping the connection's id and permissions.
upsert_connection() {
    local host="$1" port="$2" params

    params="('hostname', :'host'), ('port', :'port')"
    if [[ "$PROTOCOL" == "rdp" ]]; then
        params+=", ('security', 'any'), ('ignore-cert', 'true')"
        [[ -n "$RDP_USER" ]] && params+=", ('username', :'rdpuser')"
        [[ -n "$RDP_PASSWORD" ]] && params+=", ('password', :'rdppass')"
    elif [[ -n "$VNC_PASSWORD" ]]; then
        params+=", ('password', :'vncpass')"
    fi

    print_info "Adding $NAME's $PROTOCOL connection -> $host:$port"
    docker compose -f "$SCRIPT_DIR/docker-compose.yml" --env-file "$ENV_FILE" \
        exec -T postgres psql -1 -q -v ON_ERROR_STOP=1 -U guacamole_user -d guacamole_db \
        -v name="$NAME" -v protocol="$PROTOCOL" -v host="$host" -v port="$port" \
        -v rdpuser="$RDP_USER" -v rdppass="$RDP_PASSWORD" \
        -v vncpass="$VNC_PASSWORD" << SQL
INSERT INTO guacamole_connection (connection_name, protocol)
SELECT :'name', :'protocol'
WHERE NOT EXISTS (
    SELECT 1 FROM guacamole_connection
    WHERE connection_name = :'name' AND parent_id IS NULL
);
UPDATE guacamole_connection SET protocol = :'protocol'
WHERE connection_name = :'name' AND parent_id IS NULL;
DELETE FROM guacamole_connection_parameter WHERE connection_id = (
    SELECT connection_id FROM guacamole_connection
    WHERE connection_name = :'name' AND parent_id IS NULL
);
INSERT INTO guacamole_connection_parameter
    (connection_id, parameter_name, parameter_value)
SELECT c.connection_id, p.name, p.value
FROM guacamole_connection c, (VALUES $params) AS p(name, value)
WHERE c.connection_name = :'name' AND c.parent_id IS NULL;
INSERT INTO guacamole_connection_permission (entity_id, connection_id, permission)
SELECT e.entity_id, c.connection_id, 'READ'
FROM guacamole_connection c, guacamole_entity e
WHERE c.connection_name = :'name' AND c.parent_id IS NULL
  AND e.name = 'guacadmin' AND e.type = 'USER'
ON CONFLICT DO NOTHING;
SQL
    print_info "Done. Guacamole connection '$NAME' -> $host:$port ($PROTOCOL)."
}


# Flag parsing

while [ $# -gt 0 ]; do
    case "$1" in
        --mode) MODE="$2"; shift 2 ;;
        --name) NAME="$2"; shift 2 ;;
        --rdp-user) RDP_USER="$2"; shift 2 ;;
        --rdp-password) RDP_PASSWORD="$2"; shift 2 ;;
        --pubkey) PUBKEY="$2"; shift 2 ;;
        --protocol) PROTOCOL="$2"; shift 2 ;;
        --vnc-password) VNC_PASSWORD="$2"; shift 2 ;;
        --vps-host) VPS_HOST="$2"; shift 2 ;;
        -i|--vps-id) VPS_ID="$2"; shift 2 ;;
        --vps-public-host) VPS_PUBLIC_HOST="$2"; shift 2 ;;
        -f|--force) FORCE="1"; shift ;;
        --port) PORT_OVERRIDE="$2"; shift 2 ;;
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
if [[ "$MODE" != "tailnet" && -z "$PUBKEY" ]]; then
    print_error "--pubkey is required with --mode $MODE"
    exit 1
fi
if [[ ! "$NAME" =~ ^[A-Za-z0-9_-]+$ ]]; then
    print_error "--name must be letters, digits, dashes/underscores only (got: $NAME)"
    exit 1
fi
if [ "$PROTOCOL" != "vnc" ] && [ "$PROTOCOL" != "rdp" ]; then
    print_error "--protocol must be vnc or rdp (got: $PROTOCOL)"
    exit 1
fi
if [ -n "$VNC_PASSWORD" ] && [ "$PROTOCOL" != "vnc" ]; then
    print_error "--vnc-password only applies to --protocol vnc"
    exit 1
fi
if [[ -n "$RDP_USER$RDP_PASSWORD" && "$PROTOCOL" != "rdp" ]]; then
    print_error "--rdp-user/--rdp-password only apply to --protocol rdp"
    exit 1
fi

if [ -f "$PUBKEY" ]; then
    PUBKEY="$(cat "$PUBKEY")"
fi
if [[ "$MODE" != "self-host" ]]; then
    if [ ! -f "$ENV_FILE" ]; then
        print_error "$ENV_FILE not found — set guac up first"
        exit 1
    fi
    source "$ENV_FILE"
    if [[ "$MODE" == "tailnet" ]]; then
        add_tailnet_device
    else
        add_cloudflare_device
    fi
    exit 0
fi

if [ -z "$VPS_HOST" ] && [ -n "$VPS_ID" ]; then
    VPS_HOST="$(resolve_tailscale_peer "$VPS_ID")" || exit 1
    print_info "Resolved --vps-id '$VPS_ID' to $VPS_HOST"
fi
if [ -z "$VPS_HOST" ]; then
    VPS_HOST="$(resolve_tailscale_peer vps)" || exit 1
    print_info "No --vps-host/--vps-id given — auto-resolved to the one tailnet peer matching 'vps': $VPS_HOST"
fi

# The client's -R bind and the VPS's permitlisten need the IP; guac keeps a name
VPS_BIND_HOST="$VPS_HOST"
if [[ ! "$VPS_HOST" =~ ^[0-9.]+$ ]]; then
    VPS_BIND_HOST="$(tailscale ip -4 "$VPS_HOST")" || exit 1
fi

ensure_vps_ssh_access "$VPS_HOST" || exit 1

# The VPS's live accounts are the source of truth, not the local registry
# (which is just a cache, and can drift once more than one guac-host exists).
EXISTING_PORT="$(remote_port_for "$VPS_HOST" "$NAME" || true)"
LOCAL_PORT="$(registry_port_for "$NAME" || true)"
if [ -n "$LOCAL_PORT" ] && [ "$LOCAL_PORT" != "$EXISTING_PORT" ]; then
    print_warn "Local hosts.registry has $NAME on port $LOCAL_PORT, but the VPS says ${EXISTING_PORT:-nothing} — trusting the VPS"
fi

if [ ! -f "$ENV_FILE" ]; then
    print_error "$ENV_FILE not found — run setup.sh --prepare first"
    exit 1
fi
source "$ENV_FILE"

HAS_CONNECTION=""
guac_connection_exists "$NAME" && HAS_CONNECTION="1"

# Already have a connection for NAME right here: just update its password
# (if given) and stop, unless --force says to also rotate its VPS key.
if [ -n "$HAS_CONNECTION" ] && [ -z "$FORCE" ]; then
    PORT="$EXISTING_PORT"
    if [ -z "$VPS_PUBLIC_HOST" ]; then
        VPS_PUBLIC_HOST="$(ssh -o StrictHostKeyChecking=accept-new -i "$VPS_SSH_KEY" "tunnel@$VPS_HOST" "curl -4 -s ifconfig.me")"
    fi
    [ -n "$VNC_PASSWORD" ] && update_vnc_password
    print_info "Done. $NAME's Guacamole connection already exists here, not touching it."
    print_finalize_cmd
    exit 0
fi

PORT="$EXISTING_PORT"
if [ -z "$PORT" ] && [ -n "$PORT_OVERRIDE" ]; then
    PORT="$PORT_OVERRIDE"
    print_info "Pinned $NAME to port $PORT"
elif [ -z "$PORT" ]; then
    PORT="$(remote_next_free_port "$VPS_HOST")"
    print_info "Assigned $NAME port $PORT"
else
    print_info "Re-using $NAME's existing port $PORT"
fi
mkdir -p "$SCRIPT_DIR"
registry_remove "$NAME"
echo "$NAME $PORT" >> "$REGISTRY_FILE"


# Run

if [ -z "$VPS_PUBLIC_HOST" ]; then
    VPS_PUBLIC_HOST="$(ssh -o StrictHostKeyChecking=accept-new -i "$VPS_SSH_KEY" "tunnel@$VPS_HOST" "curl -4 -s ifconfig.me")"
    if [ -z "$VPS_PUBLIC_HOST" ]; then
        print_error "Couldn't detect the VPS's public IP — pass --vps-public-host"
        exit 1
    fi
fi

print_info "Provisioning $NAME on $VPS_HOST via ssh"
ssh -o StrictHostKeyChecking=accept-new -i "$VPS_SSH_KEY" "tunnel@$VPS_HOST" \
    "sudo bash ~/server/vps/provision-host.sh --name '$NAME' --port '$PORT' --pubkey '$PUBKEY'"

# --force rotates the key above but, if the connection already existed here
# (it must have, to even reach --force's branch past the exit above), never
# duplicates it.
if [ -n "$HAS_CONNECTION" ]; then
    [ -n "$VNC_PASSWORD" ] && update_vnc_password
    print_info "Done. $NAME's VPS key rotated; its existing Guacamole connection here wasn't touched."
    print_finalize_cmd
    exit 0
fi

print_info "Adding $NAME's $PROTOCOL connection to Guacamole"
if [ "$PROTOCOL" = "rdp" ]; then
    EXTRA_PARAMS="('security', 'any'), ('ignore-cert', 'true')"
    [[ -n "$RDP_USER" ]] && EXTRA_PARAMS+=", ('username', :'rdpuser')"
    [[ -n "$RDP_PASSWORD" ]] && EXTRA_PARAMS+=", ('password', :'rdppass')"
elif [ -n "$VNC_PASSWORD" ]; then
    EXTRA_PARAMS="('password', :'vncpass')"
else
    EXTRA_PARAMS=""
fi
PGPASSWORD="$POSTGRES_PASSWORD" docker compose -f "$SCRIPT_DIR/docker-compose.yml" --env-file "$ENV_FILE" \
    exec -T postgres psql -v ON_ERROR_STOP=1 -U guacamole_user -d guacamole_db \
    -v name="$NAME" -v host="$VPS_HOST" -v port="$PORT" -v protocol="$PROTOCOL" \
    -v vncpass="$VNC_PASSWORD" -v rdpuser="$RDP_USER" -v rdppass="$RDP_PASSWORD" << SQL
WITH new_conn AS (
    INSERT INTO guacamole_connection (connection_name, protocol)
    VALUES (:'name', :'protocol')
    RETURNING connection_id
), params AS (
    INSERT INTO guacamole_connection_parameter (connection_id, parameter_name, parameter_value)
    SELECT connection_id, p.name, p.value
    FROM new_conn, (VALUES
        ('hostname', :'host'),
        ('port', :'port')$([ -n "$EXTRA_PARAMS" ] && echo ", $EXTRA_PARAMS")
    ) AS p(name, value)
)
INSERT INTO guacamole_connection_permission (entity_id, connection_id, permission)
SELECT e.entity_id, nc.connection_id, 'READ'
FROM new_conn nc, guacamole_entity e
WHERE e.name = 'guacadmin' AND e.type = 'USER';
SQL

print_info "Done. Guacamole connection '$NAME' -> $VPS_HOST:$PORT created."
print_finalize_cmd
