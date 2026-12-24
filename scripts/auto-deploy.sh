#!/bin/bash
# Deploy on merge. Runs on the server a minute after each run (systemd timer
# server-edge-deploy.timer, systemd/), as root from this checkout (/opt/server-edge):
#
#   1. The personal site: when main on GitHub has new commits, fast-forward its checkout
#      (/opt/personal-website) to them. Caddy serves the new files at once.
#   2. This repository: when main has commits that aren't live yet, run scripts/deploy.sh (pull,
#      check the config, reload Caddy).
#
# The site goes first, so a Caddy change that needs a new page (like a 404 page) finds it there.
#
# GitHub holds no key to the server and the server opens no port for this: it only reads from
# GitHub (git fetch), like the Hold'em app's deploy helper. Whoever can merge to main can publish,
# exactly as before; nothing else can.
#
# A commit that doesn't deploy (Caddy can't load the config, local changes in a checkout, a main
# that was force-pushed) is logged once and not tried again; the next merge is tried as usual.
# Caddy keeps the config it had. Output goes to the journal: journalctl -u server-edge-deploy.
#
#   systemctl start server-edge-deploy         deploy now instead of within the minute
#   touch /var/lib/server-edge-deploy/paused   stop deploying merges (rm the file to go on)
#
# Settings read from the environment (all optional, for tests): PERSONAL_SITE_DIR (default
# /opt/personal-website), SERVER_EDGE_DEPLOY_STATE (default /var/lib/server-edge-deploy),
# SERVER_EDGE_DEPLOY_LOCK (default /run/lock/server-edge-deploy.lock).
set -euo pipefail

main() {
  cd "$(dirname "$0")/.."
  EDGE=$PWD
  SITE=${PERSONAL_SITE_DIR:-/opt/personal-website}
  STATE=${SERVER_EDGE_DEPLOY_STATE:-/var/lib/server-edge-deploy}
  mkdir -p "$STATE"

  # Never wait for a password or a host key question: fail and try again next time.
  export GIT_TERMINAL_PROMPT=0
  export GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes}"

  # One at a time, also against a manual `systemctl start`.
  exec 9>>"${SERVER_EDGE_DEPLOY_LOCK:-/run/lock/server-edge-deploy.lock}"
  flock -n 9 || return 0

  [ ! -e "$STATE/paused" ] || return 0

  local status=0
  deploy_site || status=1
  deploy_edge || status=1
  return "$status"
}

log() { echo "$*"; }

# fetch_main DIR NAME: fetches main from origin and prints its commit.
fetch_main() {
  if ! timeout 60 git -C "$1" fetch --quiet origin main; then
    log "$2: can't reach GitHub (git fetch failed); trying again next time." >&2
    return 1
  fi
  git -C "$1" rev-parse FETCH_HEAD
}

# already_failed NAME COMMIT: whether this commit already failed (and was logged).
already_failed() { [ "$(cat "$STATE/failed-$1" 2> /dev/null)" = "$2" ]; }

# failed NAME COMMIT WHY: logs the failure once and remembers the commit so it isn't retried.
failed() {
  echo "$2" > "$STATE/failed-$1"
  log "$1: NOT deployed: $(git -C "$EDGE" log -1 --format='%h %s' "$2" 2> /dev/null || echo "$2"). $3" >&2
  return 1
}

deploy_site() {
  local name=personal-website new head
  if [ ! -d "$SITE/.git" ]; then
    log "$name: no checkout at $SITE; see the README (Deploy on merge)." >&2
    return 1
  fi
  new=$(fetch_main "$SITE" "$name") || return 1
  head=$(git -C "$SITE" rev-parse HEAD)
  [ "$new" != "$head" ] || return 0
  ! already_failed "$name" "$new" || return 0

  if [ "$(git -C "$SITE" symbolic-ref --quiet --short HEAD || true)" != main ]; then
    failed "$name" "$new" "The checkout in $SITE isn't on main (git -C $SITE status)."
  elif [ -n "$(git -C "$SITE" status --porcelain --untracked-files=no)" ]; then
    failed "$name" "$new" "The checkout in $SITE has local changes (git -C $SITE status)."
  elif ! git -C "$SITE" merge-base --is-ancestor HEAD "$new"; then
    failed "$name" "$new" "main on GitHub no longer contains what's live (a force push?); update $SITE by hand."
  elif ! git -C "$SITE" merge --quiet --ff-only "$new"; then
    failed "$name" "$new" "git merge --ff-only failed (above)."
  else
    rm -f "$STATE/failed-$name"
    log "$name: live at $(git -C "$SITE" log -1 --format='%h %s')"
  fi
}

deploy_edge() {
  local name=server-edge new live
  new=$(fetch_main "$EDGE" "$name") || return 1
  # What Caddy last loaded. The first time, the checkout as it is: it was deployed by hand.
  if [ ! -s "$STATE/live-$name" ]; then
    git -C "$EDGE" rev-parse HEAD > "$STATE/live-$name"
  fi
  live=$(cat "$STATE/live-$name")
  [ "$new" != "$live" ] || return 0
  ! already_failed "$name" "$new" || return 0

  log "$name: deploying $(git -C "$EDGE" log -1 --format='%h %s' "$new")"
  if "$EDGE/scripts/deploy.sh"; then
    git -C "$EDGE" rev-parse HEAD > "$STATE/live-$name"
    rm -f "$STATE/failed-$name"
  else
    failed "$name" "$new" "scripts/deploy.sh stopped (above); Caddy keeps the config it had."
  fi
}

# The whole script is read before it runs: deploy.sh's git pull can replace this file.
main "$@"; exit $?
