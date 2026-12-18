#!/usr/bin/env bash
#
# bootstrap.sh — one-time (idempotent) droplet setup for the multi-app stack.
#   * installs Docker if missing, adds swap if none
#   * optionally stops a host nginx and closes the exposed Docker API ports
#   * uploads the edge nginx stack to /opt/stack
#   * issues a wildcard Let's Encrypt cert (DNS-01 via DigitalOcean) + weekly renewal
#   * starts the edge nginx container
#
# Usage:  cp stack.env.example stack.env  # edit
#         ./bootstrap.sh
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_env "${STACK_ENV:-$DEPLOY_DIR/stack.env}"
require BASE_DOMAIN LETSENCRYPT_EMAIL DO_DNS_TOKEN
[[ "$DO_DNS_TOKEN" != "changeme" ]] || die "Set a real DO_DNS_TOKEN in stack.env."
[[ "$BASE_DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?\.[a-z]{2,}$ ]] || die "BASE_DOMAIN '$BASE_DOMAIN' doesn't look like a domain."
STOP_HOST_NGINX="${STOP_HOST_NGINX:-no}"
CLOSE_DOCKER_API="${CLOSE_DOCKER_API:-no}"

ssh_setup

# ---------------------------------------------------------------- 1. host prep
log "Preparing droplet (Docker, swap, firewall, host nginx)"
remote_bash "$STOP_HOST_NGINX" "$CLOSE_DOCKER_API" <<'REMOTE'
set -euo pipefail
STOP_HOST_NGINX=$1; CLOSE_DOCKER_API=$2
[ "$(id -u)" -eq 0 ] || { echo "Run as root (DROPLET_USER=root)." >&2; exit 1; }

# Docker
if command -v docker >/dev/null 2>&1; then
  echo "Docker present: $(docker --version)"
else
  echo "Installing Docker via get.docker.com ..."
  curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
  sh /tmp/get-docker.sh
  systemctl enable --now docker
fi
docker compose version >/dev/null 2>&1 || { echo "docker compose plugin missing" >&2; exit 1; }

# Swap (small droplets): 2G if none exists
if [ -z "$(swapon --show --noheadings)" ]; then
  echo "No swap found; creating 2G /swapfile"
  fallocate -l 2G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=2048
  chmod 600 /swapfile; mkswap /swapfile; swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
else
  echo "Swap already configured."
fi

# Docker API exposure (2375 = unauthenticated root access)
if ss -tln | grep -qE ':(2375|2376)\s'; then
  echo "WARNING: something is LISTENING on 2375/2376 (Docker API)." >&2
  echo "         Check /etc/docker/daemon.json and the docker.service unit for a 'hosts' / '-H tcp://' setting." >&2
fi
if [ "$CLOSE_DOCKER_API" = "yes" ] && command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
  ufw delete allow 2375/tcp || true
  ufw delete allow 2376/tcp || true
  echo "Closed UFW rules for 2375/2376."
fi

# UFW must allow web traffic (no-op if already allowed / ufw inactive)
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
  ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null
fi

# Host nginx would hold ports 80/443
if systemctl list-unit-files nginx.service >/dev/null 2>&1 && systemctl is-active --quiet nginx; then
  if [ "$STOP_HOST_NGINX" = "yes" ]; then
    systemctl disable --now nginx
    echo "Stopped and disabled host nginx."
  else
    echo "Host nginx is running and will block ports 80/443. Set STOP_HOST_NGINX=yes in stack.env." >&2
    exit 1
  fi
fi
mkdir -p /opt/stack/{nginx/conf.d,certs,secrets,apps}
chmod 700 /opt/stack/secrets
REMOTE

# ------------------------------------------------------- 2. upload edge stack
log "Uploading edge nginx stack to /opt/stack"
tar -C "$DEPLOY_DIR/stack" --owner=0 --group=0 -czf - . \
  | "${SSH[@]}" 'tar -xzf - --no-same-owner -C /opt/stack'

# Remove the bare-domain redirect file from an earlier version, if present.
# (The bare domain is now served by an app: see APP_SERVE_ROOT in apps/<app>/deploy.env.)
"${SSH[@]}" "rm -f /opt/stack/nginx/conf.d/01-root.conf"

# ------------------------------------------------------------- 3. certificate
log "Wildcard certificate for ${BASE_DOMAIN} and *.${BASE_DOMAIN}"
# Token goes over stdin, never on a command line.
printf 'dns_digitalocean_token = %s\n' "$DO_DNS_TOKEN" \
  | "${SSH[@]}" 'umask 077; cat > /opt/stack/secrets/do.ini'

remote_bash "$BASE_DOMAIN" "$LETSENCRYPT_EMAIL" <<'REMOTE'
set -euo pipefail
DOMAIN=$1; EMAIL=$2
CERTBOT="docker run --rm -v /opt/stack/certs:/etc/letsencrypt -v /opt/stack/secrets:/secrets certbot/dns-digitalocean"

if [ -f "/opt/stack/certs/live/$DOMAIN/fullchain.pem" ]; then
  echo "Certificate already present; skipping issuance."
else
  $CERTBOT certonly --dns-digitalocean \
    --dns-digitalocean-credentials /secrets/do.ini \
    --dns-digitalocean-propagation-seconds 60 \
    -d "$DOMAIN" -d "*.$DOMAIN" --cert-name "$DOMAIN" \
    --email "$EMAIL" --agree-tos --no-eff-email --non-interactive
fi

# Weekly renewal; reload nginx only if a cert actually renewed.
cat > /etc/cron.d/stack-certbot <<CRON
17 3 * * 1 root $CERTBOT renew --quiet --deploy-hook "touch /etc/letsencrypt/.renewed" && [ -f /opt/stack/certs/.renewed ] && rm -f /opt/stack/certs/.renewed && docker exec nginx nginx -s reload
CRON
chmod 644 /etc/cron.d/stack-certbot
REMOTE

# --------------------------------------------------------------- 4. start edge
log "Starting edge nginx"
remote_bash <<'REMOTE'
set -euo pipefail
cd /opt/stack
if ! docker ps --format '{{.Names}}' | grep -qx nginx; then
  if ss -tln | grep -qE ':(80|443)\s'; then
    echo "Ports 80/443 are already in use by something else:" >&2
    ss -tlnp | grep -E ':(80|443)\s' >&2
    exit 1
  fi
fi
docker compose up -d
sleep 2
docker exec nginx nginx -t
docker exec nginx nginx -s reload   # picks up conf changes if nginx was already running
docker ps --filter name=^/nginx$
REMOTE

log "Bootstrap complete. Next: ./deploy-app.sh rjc"
