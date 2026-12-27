#!/usr/bin/env bash
# Deploys the commit checked out here to the Hub server: sends its images over SSH, uploads the production Compose
# file and the server-side script, and runs that script, which health-checks the release and rolls back if it fails.
# Run by hand from the owner's machine (ADR 0009); see docs/runbooks/deploy.md.
#
# Usage: HUB_VPS_HOST=<domain> scripts/deploy.sh [--check]
#   --check        run every check, on this machine and the server, then stop: nothing is sent or started
#   HUB_VPS_HOST   the server's domain name (never an IP address)
#   HUB_VPS_USER   the SSH login on the server; default: deploy
# The SSH key must already be loaded in ssh-agent: every ssh call runs in batch mode and never prompts.
set -euo pipefail

readonly REMOTE_DIR=hub   # relative to the login's home directory
readonly MIN_FREE_KB=$((2 * 1024 * 1024))

fail() {
  echo "deploy: $*" >&2
  exit 1
}

case ${1:-} in
  "") check_only=false ;;
  --check) check_only=true ;;
  *) echo "usage: HUB_VPS_HOST=<domain> $0 [--check]" >&2; exit 2 ;;
esac

host=${HUB_VPS_HOST:?"set HUB_VPS_HOST to the server's domain name"}
user=${HUB_VPS_USER:-deploy}
[[ $host =~ ^[0-9.]+$ || $host == *:* ]] && fail "HUB_VPS_HOST must be the domain name, not an IP address"
readonly target="$user@$host"

# BatchMode: fail instead of prompting for a passphrase or password. StrictHostKeyChecking: never accept an unknown or
# changed host key; the first connection is made by hand (docs/runbooks/deploy.md).
remote() {
  ssh -o BatchMode=yes -o StrictHostKeyChecking=yes "$target" "$@"
}

# Uploads a local file to the server through a temporary name, so a broken transfer never leaves a half-written file.
upload() {
  local src=$1 dest=$2 mode=$3
  remote "umask 077 && cat > $REMOTE_DIR/$dest.tmp && chmod $mode $REMOTE_DIR/$dest.tmp && mv $REMOTE_DIR/$dest.tmp $REMOTE_DIR/$dest" <"$src"
}

command -v docker >/dev/null || fail "docker is not installed"
ssh-add -l >/dev/null 2>&1 || fail "no key in ssh-agent; run ssh-add first"

cd "$(git rev-parse --show-toplevel)"
[[ -z $(git status --porcelain) ]] || fail "the working tree has uncommitted changes"
git fetch --quiet origin main
git merge-base --is-ancestor HEAD origin/main || fail "HEAD is not on origin/main"

tag=$(git rev-parse --short=7 HEAD)
for image in "hub-backend:$tag" "hub-frontend:$tag"; do
  [[ -n $(docker image ls -q "$image") ]] || fail "image $image is missing; build it first (docs/runbooks/deploy.md)"
done

echo "deploy: checking $host"
# Only the mode of .env is read, never its contents.
remote "test \"\$(stat -c %a $REMOTE_DIR/.env 2>/dev/null)\" = 600" ||
  fail "$REMOTE_DIR/.env on the server is missing or not mode 600 (docs/runbooks/production-secrets.md)"
free_kb=$(remote "df -Pk /var/lib/docker | awk 'NR == 2 { print \$4 }'")
((free_kb >= MIN_FREE_KB)) || fail "less than 2 GiB free for Docker on the server"
if $check_only; then
  echo "deploy: all checks passed for $tag; nothing sent (--check)"
  exit 0
fi

echo "deploy: sending hub-backend:$tag and hub-frontend:$tag"
docker save "hub-backend:$tag" "hub-frontend:$tag" | gzip | remote 'gunzip | docker load'

echo "deploy: uploading the Compose file and the release script"
upload infra/compose/compose.prod.yml compose.prod.yml.incoming 600
upload infra/compose/deploy-release.sh deploy-release.sh 700

echo "deploy: starting $tag"
status=0
remote "$REMOTE_DIR/deploy-release.sh $tag" || status=$?
exit "$status"
