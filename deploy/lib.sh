# Shared helpers, sourced by bootstrap.sh and deploy-app.sh. Not run directly.

log() { printf '\n\033[1;32m==>\033[0m %s\n' "$1"; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$1" >&2; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$1" >&2; exit 1; }

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# load_env FILE  -> exports every var in FILE
load_env() {
  [[ -f "$1" ]] || die "$1 not found (copy the matching *.example and fill it in)."
  set -a
  # tr strips CRs in case the file was saved with Windows line endings
  # shellcheck disable=SC1090
  source <(tr -d '\r' < "$1")
  set +a
}

require() { for v in "$@"; do [[ -n "${!v:-}" ]] || die "Set $v in your env file."; done; }

# ssh_setup: builds the SSH array using ONE multiplexed connection.
# The droplet's UFW "22/tcp LIMIT" refuses an IP after 6 new connections in
# 30s, so every step must reuse the same connection.
ssh_setup() {
  require DROPLET_HOST DROPLET_USER SSH_KEY_PATH
  SSH_PORT="${SSH_PORT:-22}"
  local key="${SSH_KEY_PATH/#\~/$HOME}"
  [[ -f "$key" ]] || die "SSH key '$key' not found."
  CONTROL_PATH="/tmp/stack-ssh-$$.sock"
  SSH=(ssh -i "$key" -p "$SSH_PORT" -o StrictHostKeyChecking=accept-new
       -o ControlMaster=auto -o "ControlPath=${CONTROL_PATH}" -o ControlPersist=300
       "${DROPLET_USER}@${DROPLET_HOST}")
  trap 'ssh -o "ControlPath=${CONTROL_PATH}" -O exit "${DROPLET_USER}@${DROPLET_HOST}" >/dev/null 2>&1 || true' EXIT
  "${SSH[@]}" true || die "Could not reach ${DROPLET_USER}@${DROPLET_HOST} over SSH (run it by hand with -v to see why)."
}

# remote_arch -> prints amd64 / arm64 for the droplet
remote_arch() {
  case "$("${SSH[@]}" 'uname -m')" in
    x86_64) echo amd64 ;;
    aarch64|arm64) echo arm64 ;;
    *) die "Unsupported droplet architecture: $("${SSH[@]}" 'uname -m')" ;;
  esac
}

# remote_bash ARG...  -> runs the script on stdin on the droplet with ARGs as $1.. (safely quoted)
remote_bash() {
  local a="" x
  for x in "$@"; do a+=" $(printf '%q' "$x")"; done
  "${SSH[@]}" "bash -s --${a}"
}
