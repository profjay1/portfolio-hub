#!/usr/bin/env bash
# Starts one release of the Hub on the server, checks it, and puts the last good release back if it fails.
# Copied to ~/hub/ by scripts/deploy.sh and run there; see docs/runbooks/deploy.md.
#
# Usage: ./deploy-release.sh <tag>      (tag: the commit's short sha, as the images are tagged)
#
# Works in its own directory: compose.prod.yml, the .env next to it (ADR 0009), and these state files:
#   compose.prod.yml.incoming   the Compose file for the new release, uploaded by deploy.sh (optional)
#   compose.prod.yml.previous   the Compose file of release-previous
#   release-current             tag of the release that last passed the health gate
#   release-previous            tag of the one before it
# Never reads .env, never prints the containers' environment, never removes volumes. `up` replaces the containers whose
# image changed, as any Compose deploy does.
set -euo pipefail

readonly COMPOSE_FILE=compose.prod.yml
readonly PING_URL=http://127.0.0.1:8081/api/v1/ping
readonly WAIT_TIMEOUT=180

fail() {
  echo "deploy-release: $*" >&2
  exit 1
}

usage() {
  echo "usage: $0 <tag>   (the release's short commit sha, e.g. 4c46bf7)" >&2
  exit 2
}

[[ $# -eq 1 ]] || usage
tag=$1
[[ $tag =~ ^[0-9a-f]{7,40}$ ]] || fail "'$tag' is not a commit sha"

cd "$(dirname "$0")"

command -v docker >/dev/null || fail "docker is not installed"
command -v curl >/dev/null || fail "curl is not installed"
docker compose version >/dev/null 2>&1 || fail "the docker compose plugin is not installed"
# The deploy user reaches Docker through the docker group; this script never uses sudo.
docker info >/dev/null 2>&1 || fail "cannot reach the Docker daemon as $(id -un) (is it running, and is $(id -un) in the docker group?)"

[[ -f .env ]] || fail "no .env in $PWD (docs/runbooks/production-secrets.md)"
for image in "hub-backend:$tag" "hub-frontend:$tag"; do
  [[ -n $(docker image ls -q "$image") ]] || fail "image $image is not loaded on this host"
done

# Starts the stack at the given tag and checks it: every container healthy (--wait), then a request through nginx to
# the backend, the same path Caddy uses.
start_and_check() {
  local release=$1
  echo "deploy-release: starting $release"
  HUB_IMAGE_TAG=$release docker compose -f "$COMPOSE_FILE" up -d --wait --wait-timeout "$WAIT_TIMEOUT" || return 1
  curl -fsS --max-time 10 --retry 3 --retry-delay 2 --retry-connrefused -o /dev/null "$PING_URL" || return 1
}

# Name, state and health of every container, and nothing else (other fields include the command line). Compose has no
# header for .Health in table format, so the header is our own.
show_states() {
  printf 'NAME\tSTATE\tHEALTH\n' >&2
  docker compose -f "$COMPOSE_FILE" ps --all --format '{{.Name}}\t{{.State}}\t{{.Health}}' >&2
}

current=$(cat release-current 2>/dev/null || true)

# Set when this run replaces the Compose file: only then does a rollback put the previous one back. Without it, the
# Compose file in place already belongs to the running release.
replaced_compose_file=false
if [[ -f $COMPOSE_FILE.incoming ]]; then
  # Keep the running release's Compose file for a rollback; redeploying the same tag keeps the existing one.
  if [[ -n $current && $current != "$tag" ]]; then
    cp "$COMPOSE_FILE" "$COMPOSE_FILE.previous"
  fi
  mv "$COMPOSE_FILE.incoming" "$COMPOSE_FILE"
  replaced_compose_file=true
fi
[[ -f $COMPOSE_FILE ]] || fail "no $COMPOSE_FILE in $PWD"

if start_and_check "$tag"; then
  if [[ -n $current && $current != "$tag" ]]; then
    echo "$current" >release-previous
  fi
  echo "$tag" >release-current
  echo "deploy-release: $tag is live and healthy"
  exit 0
fi

echo "deploy-release: $tag failed the health gate" >&2

if [[ -z $current || $current == "$tag" ]]; then
  # Nothing to go back to. The containers are left as they are, for diagnosis.
  show_states
  echo "deploy-release: a failing backend keeps restarting (restart: unless-stopped);" \
    "'docker compose -f $COMPOSE_FILE stop' halts it without removing anything" >&2
  fail "no earlier release to roll back to; see docs/runbooks/deploy.md, 'When the first deploy fails'"
fi

echo "deploy-release: rolling back to $current" >&2
if $replaced_compose_file; then
  cp "$COMPOSE_FILE.previous" "$COMPOSE_FILE"
fi
if start_and_check "$current"; then
  fail "$tag failed; rolled back to $current, which is live and healthy"
fi
show_states
fail "$tag failed, and the rollback to $current failed too; the site is down (docs/runbooks/deploy.md)"
