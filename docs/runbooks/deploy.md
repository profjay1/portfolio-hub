# Deploy a release (and roll it back)

**When:** to put a commit from `main` live, and to go back to the release before it.
**Result:** the Hub runs the images built from that commit, checked healthy; if they fail the check, the previous
release is running again.
**Last rehearsed:** 2026-12-25, locally: the server-side script against the current scripts (scenarios 1-5b and
shellcheck), and `deploy.sh`'s refusal paths. Not yet against the server; record the first real deploy here.

`scripts/deploy.sh` runs on your machine. It sends the images over SSH, uploads `infra/compose/compose.prod.yml` and
`infra/compose/deploy-release.sh` to `~/hub/`, and runs the latter on the server, which starts the release, checks it
and rolls back on failure. Neither script reads `~/hub/.env` or prints the containers' environment.

## Before the first deploy
- `~/hub/.env` exists on the server (`docs/runbooks/production-secrets.md`).
- The server's host key is in your `known_hosts` under its domain name. The script refuses unknown host keys and never
  prompts, so on a new machine connect once by hand:
  ```bash
  ssh "${HUB_VPS_USER:-deploy}@$HUB_VPS_HOST" true
  ```
  When it asks to accept the key, compare the fingerprint it shows with the one in the DigitalOcean console (the
  droplet's console, `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`). Accept only if they match.

## 1. Build the images (on your machine)
From a clean checkout of the commit to deploy, which must be on `origin/main`:
```bash
git switch main && git pull --ff-only
tag=$(git rev-parse --short=7 HEAD)
docker build -t "hub-backend:$tag" backend
docker build -t "hub-frontend:$tag" frontend
```

## 2. Deploy
From the clean checkout of `main` you built in step 1:
```bash
ssh-add                                  # once per session; the script never prompts for a passphrase
export HUB_VPS_HOST=<domain>             # the domain name, never the IP address
# export HUB_VPS_USER=<login>            # only if the SSH login is not `deploy`
scripts/deploy.sh --check                # every check, here and on the server; sends and starts nothing
```
`--check` runs every check the deploy runs, here and on the server (`.env` present with mode 600, 2 GiB free for
Docker), then stops. The checks here refuse uncommitted changes, a commit not on `origin/main` and missing images, so
run it after the build, from a clean `main`. When it passes, deploy:
```bash
scripts/deploy.sh
```

## 3. Read the result
The last line says what happened, and the exit code matches:
- `<tag> is live and healthy` (exit 0): done. `~/hub/release-current` holds the tag.
- `<tag> failed; rolled back to <previous>, which is live and healthy` (exit 1): the site is up on the old release.
  Find out why the new one failed (below) before trying again.
- `... and the rollback to <previous> failed too; the site is down` (exit 1): read the logs (below) and fix forward,
  or roll back by hand to an older tag still loaded on the server (`docker image ls hub-backend`).
- A `deploy:` message before `starting <tag>`: a check on your machine or the server failed, and nothing changed.

To see why a release failed, on the server:
```bash
cd ~/hub
docker compose -f compose.prod.yml ps --all --format '{{.Name}}\t{{.State}}\t{{.Health}}'   # name, state, health
docker compose -f compose.prod.yml logs --tail 100 backend
```
Never run `docker compose config` or `docker inspect` there: both print the secrets.

## Roll back by hand
To go back to the previous release when the current one passed the check but is wrong:
```bash
ssh "${HUB_VPS_USER:-deploy}@$HUB_VPS_HOST"
cd ~/hub
cp compose.prod.yml.previous compose.prod.yml.incoming
./deploy-release.sh "$(cat release-previous)"
```
The script treats it as a normal release: it checks it, and the two tags swap in `release-current` and
`release-previous`.

## When the first deploy fails
There is nothing to roll back to, so the containers are left as they are. Because of `restart: unless-stopped`, a
backend that fails keeps restarting; `docker compose -f compose.prod.yml stop` in `~/hub` halts it without removing
anything. Read the logs as above, fix the cause (often a value in `.env`; see the one-time values in
`production-secrets.md`), and run `scripts/deploy.sh` again.

## Database migrations and rollback
A rollback runs the previous images against the same database; Flyway migrations only go forward. The older backend
ignores migrations newer than its own, so a rollback works **only if every migration is backwards compatible**: add
columns and tables, do not rename or drop what the previous release still reads. That is on the PR checklist. A
change that breaks this needs two releases: first stop using the old column, then remove it.
