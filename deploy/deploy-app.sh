#!/usr/bin/env bash
#
# deploy-app.sh <app> — build, verify, ship and (re)start one app behind the edge nginx.
#
#   1. build for the droplet's CPU arch, verify the image platform matches
#   2. ship the image over SSH (docker save | ssh | docker load) — no registry
#   3. upload runtime secrets (mode 600) + compose file
#   4. stop the old container, run migrations on the data volume
#   5. render + validate the nginx server file (rolls back if `nginx -t` fails)
#   6. start the app, health-check through nginx; roll back to the previous image on failure
#
# Usage:  ./deploy-app.sh rjc        (needs stack.env + apps/rjc/{deploy,runtime}.env)
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

APP_DIR_NAME="${1:-}"
[[ -n "$APP_DIR_NAME" && -d "$DEPLOY_DIR/apps/$APP_DIR_NAME" ]] || die "Usage: $0 <app>   (apps: $(ls "$DEPLOY_DIR/apps" | tr '\n' ' '))"
APP_CFG_DIR="$DEPLOY_DIR/apps/$APP_DIR_NAME"

load_env "${STACK_ENV:-$DEPLOY_DIR/stack.env}"
load_env "$APP_CFG_DIR/deploy.env"
[[ -f "$APP_CFG_DIR/runtime.env" ]] || die "$APP_CFG_DIR/runtime.env not found (copy runtime.env.example)."
require BASE_DOMAIN APP_NAME APP_SUBDOMAIN APP_PORT IMAGE_DIR IMAGE_NAME IMAGE_TAG

[[ "$APP_NAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || die "APP_NAME '$APP_NAME' invalid (letters, digits, _ . - ; no '/')."
[[ "$APP_SUBDOMAIN" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "APP_SUBDOMAIN '$APP_SUBDOMAIN' invalid."
[[ "$APP_PORT" =~ ^[0-9]+$ ]] || die "APP_PORT must be a number."
MEM_LIMIT="${MEM_LIMIT:-256m}"
HEALTH_PATH="${HEALTH_PATH:-/}"
MIGRATE_CMD="${MIGRATE_CMD:-}"
IMAGE="${IMAGE_NAME}:${IMAGE_TAG}"
HOST="${APP_SUBDOMAIN}.${BASE_DOMAIN}"
APP_SERVE_ROOT="${APP_SERVE_ROOT:-no}"
SERVER_NAMES="$HOST"
[[ "$APP_SERVE_ROOT" == yes ]] && SERVER_NAMES="$HOST $BASE_DOMAIN"
REMOTE_APP_DIR="/opt/stack/apps/${APP_NAME}"
BUILD_DIR="$(cd "$APP_CFG_DIR" && cd "$IMAGE_DIR" && pwd)"

command -v docker >/dev/null || die "docker is not installed locally."
[[ -f "$BUILD_DIR/Dockerfile" ]] || die "No Dockerfile in $BUILD_DIR (IMAGE_DIR=$IMAGE_DIR)."

ssh_setup

# ----------------------------------------------------- 1. build + compatibility
ARCH="$(remote_arch)"
log "Droplet is linux/${ARCH}; building ${IMAGE} from ${BUILD_DIR}"
docker build --platform "linux/${ARCH}" -t "$IMAGE" "$BUILD_DIR"

L_OS="$(docker image inspect --format '{{.Os}}' "$IMAGE")"
L_ARCH="$(docker image inspect --format '{{.Architecture}}' "$IMAGE")"
[[ "$L_OS" == linux && "$L_ARCH" == "$ARCH" ]] || die "Image is ${L_OS}/${L_ARCH}, droplet is linux/${ARCH}."
log "Image platform ${L_OS}/${L_ARCH} matches droplet"

# ------------------------------------------------------ droplet preconditions
remote_bash "$APP_NAME" <<'REMOTE' || die "Droplet isn't ready. Run ./bootstrap.sh first."
set -e
command -v docker >/dev/null
docker compose version >/dev/null
docker network inspect edge >/dev/null
docker ps --format '{{.Names}}' | grep -qx nginx
REMOTE

# Remember what's running so we can roll back, and keep it from becoming dangling.
PREV_ID="$("${SSH[@]}" "docker inspect -f '{{.Image}}' '${APP_NAME}' 2>/dev/null || true")"
PREV_TAG=""
if [[ -n "$PREV_ID" ]]; then
  PREV_TAG="${IMAGE_NAME}:previous"
  "${SSH[@]}" "docker tag '${PREV_ID}' '${PREV_TAG}'"
  log "Current container uses ${PREV_ID:0:19}; saved as ${PREV_TAG} for rollback"
fi

# --------------------------------------------------------------- 2. transfer
log "Sending ${IMAGE} to the droplet over SSH"
docker save "$IMAGE" | gzip | "${SSH[@]}" 'gunzip | docker load'

# ------------------------------------------------------------ 3. config files
log "Uploading ${APP_NAME} config to ${REMOTE_APP_DIR}"
"${SSH[@]}" "mkdir -p '${REMOTE_APP_DIR}'"
"${SSH[@]}" "cat > '${REMOTE_APP_DIR}/compose.yml'" < "$DEPLOY_DIR/templates/app-compose.yml"
printf 'APP_NAME=%s\nIMAGE=%s\nMEM_LIMIT=%s\n' "$APP_NAME" "$IMAGE" "$MEM_LIMIT" \
  | "${SSH[@]}" "cat > '${REMOTE_APP_DIR}/.env'"
tr -d '\r' < "$APP_CFG_DIR/runtime.env" \
  | "${SSH[@]}" "umask 077; cat > '${REMOTE_APP_DIR}/runtime.env'"

COMPOSE="docker compose -p '${APP_NAME}' --project-directory '${REMOTE_APP_DIR}'"

rollback() {
  warn "Deployment failed."
  if [[ -n "$PREV_TAG" ]]; then
    warn "Rolling back to ${PREV_TAG} ..."
    "${SSH[@]}" "IMAGE='${PREV_TAG}' ${COMPOSE} up -d --force-recreate" \
      && warn "Rolled back. NOTE: database migrations are NOT reverted." \
      || warn "Rollback failed; inspect with: ssh ... docker logs ${APP_NAME}"
  else
    warn "No previous version to roll back to."
  fi
}

# --------------------------------------------------------------- 4. migrations
if [[ -n "$MIGRATE_CMD" ]]; then
  log "Running migrations (app is stopped during this step)"
  "${SSH[@]}" "${COMPOSE} stop >/dev/null 2>&1 || true"
  # shellcheck disable=SC2016
  remote_bash "$APP_NAME" "$IMAGE" "$MIGRATE_CMD" "$REMOTE_APP_DIR" <<'REMOTE' || { "${SSH[@]}" "${COMPOSE} start >/dev/null 2>&1 || true"; die "Migration failed; previous container restarted (check the DB state)."; }
set -euo pipefail
docker run --rm --env-file "$4/runtime.env" -v "$1-data:/data" "$2" sh -c "$3"
REMOTE
fi

# ------------------------------------------------------------ 5. nginx server file
if [[ "$APP_SERVE_ROOT" == yes ]]; then
  OTHER="$("${SSH[@]}" "grep -lE 'server_name[^;]*[ ]${BASE_DOMAIN//./\.}[ ;]' /opt/stack/nginx/conf.d/*.conf 2>/dev/null | grep -v '/${APP_NAME}.conf' || true")"
  [[ -z "$OTHER" ]] || die "Another nginx file already serves ${BASE_DOMAIN}: ${OTHER}"
fi
log "Installing nginx server block for: ${SERVER_NAMES}"
CONF="/opt/stack/nginx/conf.d/${APP_NAME}.conf"
sed -e "s|__APP_NAME__|${APP_NAME}|g" -e "s|__SERVER_NAMES__|${SERVER_NAMES}|g" \
    -e "s|__BASE_DOMAIN__|${BASE_DOMAIN}|g" -e "s|__APP_PORT__|${APP_PORT}|g" \
    "$DEPLOY_DIR/templates/app.conf.tpl" | "${SSH[@]}" "cat > '${CONF}.new'"

remote_bash "$CONF" <<'REMOTE' || { rollback; die "nginx rejected the new config; old config restored."; }
set -euo pipefail
CONF=$1
[ -f "$CONF" ] && cp "$CONF" "$CONF.bak" || true
mv "$CONF.new" "$CONF"
if ! docker exec nginx nginx -t; then
  if [ -f "$CONF.bak" ]; then mv "$CONF.bak" "$CONF"; else rm -f "$CONF"; fi
  exit 1
fi
rm -f "$CONF.bak"
REMOTE

# ------------------------------------------------------------ 6. start + verify
log "Starting ${APP_NAME}"
"${SSH[@]}" "${COMPOSE} up -d --force-recreate" || { rollback; die "compose up failed."; }
"${SSH[@]}" "docker exec nginx nginx -s reload"

log "Health check: https://${HOST}${HEALTH_PATH} (via nginx on the droplet)"
ok=no
for i in $(seq 1 20); do
  if "${SSH[@]}" "curl -fsS -o /dev/null --max-time 5 --resolve '${HOST}:443:127.0.0.1' 'https://${HOST}${HEALTH_PATH}'" 2>/dev/null; then ok=yes; break; fi
  sleep 3
done
if [[ "$ok" != yes ]]; then
  "${SSH[@]}" "docker logs --tail 30 '${APP_NAME}' 2>&1 || true" >&2
  rollback
  die "Health check failed."
fi

"${SSH[@]}" "docker image prune -f >/dev/null"
log "Deployed ${IMAGE} -> https://${HOST}"
