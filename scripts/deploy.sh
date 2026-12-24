#!/bin/bash
# Publishes a change to the Caddy config. Run as root from the checkout on the server
# (/opt/server-edge):
#
#   ./scripts/deploy.sh
#
# Steps:
#   1. git pull (fast-forward only) the main branch. SKIP_GIT=1 uses the checkout as it is.
#   2. Check the new config in a one-off container. A config Caddy can't load stops here, and the
#      running Caddy keeps the old one.
#   3. Start Caddy if it isn't running, or recreate it if docker-compose.yml changed (a new image,
#      for example: a few seconds without HTTPS). Otherwise nothing happens here.
#   4. Reload the config. A reload keeps open connections; live sockets get up to 5 minutes on the
#      old config (stream_close_delay in the site files).
set -euo pipefail

cd "$(dirname "$0")/.."

# Always this repository's compose file and project, even in a shell where the Hold'em app's
# `holdem` shortcut has set COMPOSE_FILE (or COMPOSE_PROJECT_NAME) for its own files.
export COMPOSE_FILE=docker-compose.yml
unset COMPOSE_PROJECT_NAME

log() { echo "$(date -u +%H:%M:%S) $*"; }

# 1. The new config.
if [ "${SKIP_GIT:-}" != 1 ]; then
  if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "The checkout has local changes; commit them in the repository instead (git status)." >&2
    exit 1
  fi
  log "Pulling ..."
  git pull --quiet --ff-only origin main
fi
log "Config at $(git log -1 --format='%h %s')"

# 2. Check it before the running Caddy sees it.
log "Checking the config ..."
if ! docker compose run --rm --no-deps -T caddy \
    caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile; then
  echo "Caddy can't load this config; nothing was changed. Fix it in the repository first." >&2
  exit 1
fi

# 3. Running, with the current docker-compose.yml.
docker compose up --detach --wait caddy

# 4. Reload.
docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile \
  --address unix//config/admin.sock
log "Reloaded Caddy."
docker compose ps
