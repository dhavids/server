#!/bin/bash
# Sets up a self-contained guac box: guac (guacd, webapp, postgres) behind a
# Caddy front that serves a pointer page at / and each service under its own
# path, published on the box's own cloudflared tunnel and on the tailnet
# through Tailscale Serve, with everything starting at boot. The box's names
# come from srv/.env (see .env.example). Run tailscale-ssh.sh first, so the
# box is on the tailnet. Safe to re-run: each step skips what is already done.
set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SERVER_ROOT="$(dirname "$SCRIPT_DIR")"
readonly SRV_ENV="$SCRIPT_DIR/.env"
readonly GUAC_DIR="$SERVER_ROOT/guac"
readonly GUAC_ENV="$GUAC_DIR/.env"
readonly GUAC_IMAGE="guacamole/guacamole:1.6.0"
readonly FRONT_URL="http://127.0.0.1:8000"
readonly RELAY_CONF="/etc/ssh/sshd_relay_config"
readonly RELAY_GROUP="guac-relay"
readonly RELAY_URL="ssh://127.0.0.1:2222"
# Ports guac/add-host.sh hands out to devices, from its BASE_PORT
readonly RELAY_PORTS="20001:20999"
source "$SERVER_ROOT/utils/sh/print.sh"
source "$SERVER_ROOT/utils/sh/guard.sh"

PUBLIC_HOST=""
SSH_HOST=""
TUNNEL_NAME=""
CF_PROTOCOL=""
ONLY=""
SKIP=""
START=""


# Usage

usage() {
    cat << 'USAGE'
Usage: sudo bash setup.sh [options]

Copy .env.example to .env and fill it in first.

Optional:
  --only STEPS   Run only these comma-separated steps
  --skip STEPS   Run all steps except these comma-separated ones
  --start STEP   Resume from this step onward
  --list-steps   Print the steps and exit
  -h, --help     Show this help and exit
USAGE
}

list_steps() {
    cat << 'STEPS'
Steps (run in this order):
  docker   Install Docker
  guac     Write guac/.env, generate guac's schema once, start the stack
  front    Collect each <target>/srv.caddy route, build the pointer page,
           start Caddy on 127.0.0.1:8000
  serve    Tailscale Serve: https://<box>.<tailnet>.ts.net -> the front
  relay    A second sshd on 127.0.0.1:2222, keys only, for device relay
           accounts (guac/add-host.sh --mode cloudflare)
  tunnel   This box's cloudflared tunnel: login once, create once, the
           ingress fragment and DNS routes for PUBLIC_HOST (the front) and
           SSH_HOST (the relay sshd), service
  boot     Enable docker, tailscaled, sshd-relay and cloudflared at boot
  verify   Check the pointer page and guac answer locally, print both URLs
STEPS
}


# Step dispatch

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


# Steps

step_docker() {
    bash "$SERVER_ROOT/utils/sh/install-req.sh" docker
}

step_guac() {
    local password="" schema="$GUAC_DIR/initdb/01-schema.sql"

    # The password is generated once and kept: postgres only reads it on first init
    if [[ -f "$GUAC_ENV" ]]; then
        password="$(source "$GUAC_ENV"; echo "${POSTGRES_PASSWORD:-}")"
    fi
    if [[ -z "$password" ]]; then
        password="$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 32 || true)"
        print_info "guac: generated a new POSTGRES_PASSWORD"
    fi
    cat > "$GUAC_ENV" << ENV
POSTGRES_PASSWORD="$password"
TAILSCALE_IP="$(tailscale ip -4 | head -n 1)"
GUAC_BIND="127.0.0.1"
ENV
    chmod 600 "$GUAC_ENV"
    print_info "guac: wrote $GUAC_ENV"

    if [[ ! -s "$schema" ]]; then
        print_info "guac: generating the postgres schema from $GUAC_IMAGE"
        mkdir -p "$(dirname "$schema")"
        docker run --rm "$GUAC_IMAGE" /opt/guacamole/bin/initdb.sh --postgresql \
            > "$schema" || { rm -f "$schema"; print_error "guac: schema failed"; exit 1; }
    fi

    docker compose -f "$GUAC_DIR/docker-compose.yml" --env-file "$GUAC_ENV" up -d
}

step_front() {
    local runtime="$SCRIPT_DIR/runtime" route target links="" before after

    before="$(cat "$runtime"/routes/* "$runtime/www/index.html" 2> /dev/null \
        | md5sum || true)"
    rm -rf "$runtime/routes"
    mkdir -p "$runtime/routes" "$runtime/www"
    for route in "$SERVER_ROOT"/*/srv.caddy; do
        [[ -f "$route" ]] || continue
        target="$(basename "$(dirname "$route")")"
        cp "$route" "$runtime/routes/$target.caddy"
        # Each route's '# link: <path> <title>' line becomes one entry on the page
        links+="$(sed -n \
            's|^# link: \([^ ]*\) \(.*\)|    <li><a href="\1">\2</a></li>|p' \
            "$route")"$'\n'
        print_info "front: route from $target/srv.caddy"
    done
    cat > "$runtime/www/index.html" << HTML
<!DOCTYPE html>
<html>
<head><meta charset="utf-8"><title>$(hostname)</title></head>
<body>
  <h1>$(hostname)</h1>
  <ul>
$links  </ul>
</body>
</html>
HTML
    after="$(cat "$runtime"/routes/* "$runtime/www/index.html" | md5sum)"

    docker compose -f "$SCRIPT_DIR/docker-compose.yml" up -d
    # Caddy runs with its admin API off, so a changed route needs a restart
    if [[ "$before" != "$after" ]]; then
        docker compose -f "$SCRIPT_DIR/docker-compose.yml" restart caddy
    fi
}

step_serve() {
    local status
    status="$(tailscale serve status 2> /dev/null || true)"
    if grep -qF "proxy $FRONT_URL" <<< "$status"; then
        print_info "serve: already proxies to $FRONT_URL"
        return
    fi
    tailscale serve --bg --https=443 "$FRONT_URL"
}

# Device relays get their own sshd, so the tunnel's ssh hostname never
# reaches the box's main sshd and its password logins
step_relay() {
    getent group "$RELAY_GROUP" &> /dev/null || groupadd "$RELAY_GROUP"
    cat > "$RELAY_CONF" << CONF
Port 2222
ListenAddress 127.0.0.1
HostKey /etc/ssh/ssh_host_ed25519_key
PidFile /run/sshd-relay.pid
AllowGroups $RELAY_GROUP
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
AllowTcpForwarding remote
GatewayPorts clientspecified
AllowAgentForwarding no
X11Forwarding no
PermitTTY no
CONF
    cat > /etc/systemd/system/sshd-relay.service << UNIT
[Unit]
Description=sshd for guac device relays, behind the tunnel's SSH_HOST
After=network.target

[Service]
ExecStartPre=/bin/mkdir -p /run/sshd
ExecStartPre=/usr/sbin/sshd -t -f $RELAY_CONF
ExecStart=/usr/sbin/sshd -D -f $RELAY_CONF
Restart=on-failure

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
    systemctl enable sshd-relay &> /dev/null
    systemctl restart sshd-relay
    print_info "relay: sshd-relay listens on 127.0.0.1:2222 for $RELAY_GROUP"

    # guacd reaches the devices' forwards on its network's gateway, which an
    # active ufw drops like any other incoming traffic
    if [[ "$(ufw status 2> /dev/null || true)" == "Status: active"* ]]; then
        local guacd network subnet gateway
        guacd="$(docker compose -f "$GUAC_DIR/docker-compose.yml" --env-file "$GUAC_ENV" \
            ps -q guacd)"
        network="$(docker inspect -f \
            '{{range $name, $_ := .NetworkSettings.Networks}}{{$name}}{{end}}' "$guacd")"
        read -r subnet gateway <<< "$(docker network inspect -f \
            '{{range .IPAM.Config}}{{.Subnet}} {{.Gateway}}{{end}}' "$network")"
        ufw allow proto tcp from "$subnet" to "$gateway" port "$RELAY_PORTS" \
            comment "guacd to device relays" > /dev/null
        print_info "relay: ufw lets $subnet reach $gateway:$RELAY_PORTS"
    fi
}

step_tunnel() {
    local cf_env="$SERVER_ROOT/cloudflared/.env"

    {
        echo "CF_TUNNEL_NAME=\"$TUNNEL_NAME\""
        [[ -n "$CF_PROTOCOL" ]] && echo "CF_PROTOCOL=\"$CF_PROTOCOL\""
    } > "$cf_env"

    # A service with its own hostname adds a fragment in its own folder
    cat > "$SCRIPT_DIR/cloudflared.ingress.yml" << FRAGMENT
  - hostname: $PUBLIC_HOST
    service: $FRONT_URL
  - hostname: $SSH_HOST
    service: $RELAY_URL
FRAGMENT

    bash "$SERVER_ROOT/cloudflared/start.sh"
    cloudflared tunnel route dns --overwrite-dns "$TUNNEL_NAME" "$PUBLIC_HOST"
    cloudflared tunnel route dns --overwrite-dns "$TUNNEL_NAME" "$SSH_HOST"
}

step_boot() {
    local unit
    for unit in docker tailscaled sshd-relay cloudflared; do
        if ! systemctl cat "$unit" &> /dev/null; then
            print_warn "boot: no $unit unit yet — run its step first"
        elif systemctl is-enabled --quiet "$unit"; then
            print_info "boot: $unit already enabled"
        else
            systemctl enable "$unit"
            print_info "boot: $unit enabled"
        fi
    done
}

step_verify() {
    local path code="" ts_name
    for path in / /guacamole/; do
        for _ in $(seq 1 30); do
            code="$(curl -s -o /dev/null -w '%{http_code}' "$FRONT_URL$path" || true)"
            [[ "$code" == "200" ]] && break
            sleep 2
        done
        if [[ "$code" != "200" ]]; then
            print_error "verify: no answer at $FRONT_URL$path (last code: ${code:-none})"
            exit 1
        fi
        print_info "verify: $FRONT_URL$path answers"
    done
    ts_name="$(tailscale status --json | python3 -c \
        'import json, sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')"
    print_info "Tailnet: https://$ts_name/"
    print_info "Public:  https://$PUBLIC_HOST/"
    print_info "Relay:   $SSH_HOST (devices, --mode cloudflare)"
    code="$(curl -s -o /dev/null -w '%{http_code}' \
        -d 'username=guacadmin&password=guacadmin' \
        "$FRONT_URL/guacamole/api/tokens" || true)"
    if [[ "$code" == "200" ]]; then
        print_warn "verify: guacadmin/guacadmin still logs in — change it straight away"
    fi
}


# Flag parsing

while [[ $# -gt 0 ]]; do
    case "$1" in
        --only) ONLY="$2"; shift 2 ;;
        --skip) SKIP="$2"; shift 2 ;;
        --start) START="$2"; shift 2 ;;
        --list-steps) list_steps; exit 0 ;;
        -h|--help) usage; exit 0 ;;
        *) print_error "Unknown flag: $1"; usage; exit 1 ;;
    esac
done

require_root || { usage; exit 1; }
if [[ ! -f "$SRV_ENV" ]]; then
    print_error "No $SRV_ENV — copy .env.example to .env and fill it in"
    exit 1
fi
source "$SRV_ENV"
if [[ -z "$PUBLIC_HOST" ]]; then
    print_error "PUBLIC_HOST is not set in $SRV_ENV"
    exit 1
fi
TUNNEL_NAME="${TUNNEL_NAME:-$(hostname)-tunnel}"
SSH_HOST="${SSH_HOST:-ssh-$PUBLIC_HOST}"
if ! tailscale ip -4 &> /dev/null; then
    print_error "Not on a tailnet — run utils/sh/tailscale-ssh.sh first"
    exit 1
fi


# Run

should_run "docker" && step_docker
should_run "guac"   && step_guac
should_run "front"  && step_front
should_run "serve"  && step_serve
should_run "relay"  && step_relay
should_run "tunnel" && step_tunnel
should_run "boot"   && step_boot
should_run "verify" && step_verify

print_info "Done."
