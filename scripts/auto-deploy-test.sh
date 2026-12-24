#!/bin/bash
# Checks scripts/auto-deploy.sh (deploy on merge) against local stand-ins: two bare repositories in
# place of GitHub, checkouts in place of /opt/personal-website and /opt/server-edge, and a fake
# `docker` that fails the config check when the Caddyfile contains BROKEN. CI runs it; it also runs
# anywhere with git (no Docker, no network).
set -euo pipefail

src=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export PERSONAL_SITE_DIR=$work/opt/personal-website
export SERVER_EDGE_DEPLOY_STATE=$work/state
export SERVER_EDGE_DEPLOY_LOCK=$work/lock
export DOCKER_LOG=$work/docker.log
touch "$DOCKER_LOG"

# The fake docker.
mkdir -p "$work/bin"
cat > "$work/bin/docker" << 'SH'
#!/bin/bash
if [ "$1 $2" = "compose run" ]; then ! grep -q BROKEN caddy/Caddyfile; exit; fi
echo "docker $*" >> "$DOCKER_LOG"
SH
chmod +x "$work/bin/docker"
export PATH="$work/bin:$PATH"

# "GitHub": each repository with one commit on main. server-edge's is this working tree.
mkdir -p "$work/dev/site/public" "$work/dev/edge"
echo v1 > "$work/dev/site/public/index.html"
(cd "$src" && tar --exclude=./.git -cf - .) | tar -C "$work/dev/edge" -xf -
for r in site edge; do
  git -C "$work/dev/$r" init --quiet -b main
  git -C "$work/dev/$r" add -A
  git -C "$work/dev/$r" commit --quiet -m "$r v1"
  git clone --quiet --bare "$work/dev/$r" "$work/$r.git"
  git -C "$work/dev/$r" remote add origin "$work/$r.git"
done

# The server's checkouts, deployed by hand.
mkdir -p "$work/opt"
git clone --quiet "$work/site.git" "$PERSONAL_SITE_DIR"
git clone --quiet "$work/edge.git" "$work/opt/server-edge"

run() { "$work/opt/server-edge/scripts/auto-deploy.sh" > "$work/out" 2>&1; }
merge() { # merge REPO FILE TEXT: a commit on main in "GitHub"
  echo "$3" > "$work/dev/$1/$2"
  git -C "$work/dev/$1" commit --quiet -am "$1: $3"
  git -C "$work/dev/$1" push --quiet origin main
}
reloads() { grep -c 'caddy reload' "$DOCKER_LOG" || true; }
site_is() { [ "$(cat "$PERSONAL_SITE_DIR/public/index.html")" = "$1" ]; }
fail() { echo "FAIL: $*"; cat "$work/out"; exit 1; }
pass() { echo "ok: $*"; }

run || fail "nothing new should succeed"
[ "$(reloads)" = 0 ] || fail "nothing new should not reload Caddy"
pass "nothing to deploy"

merge site public/index.html v2
merge edge caddy/Caddyfile "$(cat "$src/caddy/Caddyfile")
# change 2"
run || fail "a merge to each repository should deploy"
site_is v2 || fail "the site should be at v2"
[ "$(reloads)" = 1 ] || fail "Caddy should be reloaded once"
pass "a merge to each repository goes live"

merge edge caddy/Caddyfile BROKEN
if run; then fail "a config Caddy can't load should fail"; fi
grep -q 'NOT deployed' "$work/out" || fail "the failure should be logged"
[ "$(reloads)" = 1 ] || fail "a broken config should not be reloaded"
run || fail "a failed commit should be skipped the next time, quietly"
[ ! -s "$work/out" ] || fail "a failed commit should be logged only once"
pass "a broken Caddy config is refused once and not retried"

merge edge caddy/Caddyfile "$(cat "$src/caddy/Caddyfile")"
run || fail "the fix should deploy"
[ "$(reloads)" = 2 ] || fail "the fix should reload Caddy"
[ ! -e "$SERVER_EDGE_DEPLOY_STATE/failed-server-edge" ] || fail "the failure should be cleared"
pass "the next merge after a failure deploys"

touch "$SERVER_EDGE_DEPLOY_STATE/paused"
merge site public/index.html v3
run || fail "paused should succeed"
site_is v2 || fail "paused should not deploy"
rm "$SERVER_EDGE_DEPLOY_STATE/paused"
run || fail "resumed should deploy"
site_is v3 || fail "resumed should deploy v3"
pass "pause and resume"

echo edited > "$PERSONAL_SITE_DIR/public/index.html"
merge site public/index.html v4
if run; then fail "local changes in the site's checkout should fail"; fi
grep -q 'local changes' "$work/out" || fail "local changes should be named"
run || fail "the same commit should be skipped the next time"
git -C "$PERSONAL_SITE_DIR" checkout --quiet -- .
merge site public/index.html v5
run || fail "the next merge after cleaning up should deploy"
site_is v5 || fail "the site should be at v5"
pass "local changes in a checkout stop the deploy, not the server"

echo "All auto-deploy checks passed."
