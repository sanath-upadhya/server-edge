#!/bin/bash
# Nightly snapshot of the shared OpenBao (openbao/docker-compose.yml): every secret, policy and
# login the apps on this server use, in one file. Runs from systemd (openbao-snapshot.timer,
# systemd/) as root from this checkout (/opt/server-edge). See the README, "OpenBao".
#
# It logs in with the openbao-backup AppRole, which may only take snapshots, asks OpenBao's API for
# a Raft snapshot, revokes the login again and keeps the last 7 snapshots. A snapshot is encrypted
# by OpenBao itself: it can't be read without the unseal key, which is never copied with it. To
# restore one, see the README.
#
#   $DIR/openbao-YYYY-MM-DDTHHMMSSZ.snap   one file per run, mode 600
#
# Optionally it also copies each snapshot off the server with rclone (the rclone/rclone image, so
# the host needs no rclone), and pings a dead man's switch (a healthchecks.io-style URL) when it's
# done, so a night without a snapshot gets noticed.
#
#   systemctl start openbao-snapshot      take one now
#   journalctl -u openbao-snapshot        what it did
#
# Settings read from the environment (all optional; the systemd unit reads
# /etc/server-edge/openbao/backup.env if it exists):
#   OPENBAO_ADDR              default http://127.0.0.1:8200
#   OPENBAO_LOGIN_DIR         where the AppRole login is kept, as openbao-backup-role-id and
#                             openbao-backup-secret-id (default /etc/server-edge/openbao)
#   OPENBAO_SNAPSHOT_DIR      default /var/lib/server-edge-openbao/snapshots
#   OPENBAO_SNAPSHOT_KEEP     how many to keep (default 7)
#   OPENBAO_BACKUP_REMOTE     an rclone destination such as storagebox:openbao; empty: no copy
#   OPENBAO_RCLONE_CONFIG     rclone's config file (default /etc/holdem/rclone.conf, the one the
#                             Hold'em app's backups already use)
#   OPENBAO_BACKUP_PING_URL   pinged after a good run, and at /fail after a failed one
set -euo pipefail

ADDR=${OPENBAO_ADDR:-http://127.0.0.1:8200}
LOGIN_DIR=${OPENBAO_LOGIN_DIR:-/etc/server-edge/openbao}
DIR=${OPENBAO_SNAPSHOT_DIR:-/var/lib/server-edge-openbao/snapshots}
KEEP=${OPENBAO_SNAPSHOT_KEEP:-7}
REMOTE=${OPENBAO_BACKUP_REMOTE:-}
RCLONE_CONFIG=${OPENBAO_RCLONE_CONFIG:-/etc/holdem/rclone.conf}
PING=${OPENBAO_BACKUP_PING_URL:-}

umask 077
mkdir -p "$DIR"
work=$(mktemp -d)
token_header="$work/token-header"
done_ok=false

finish() {
  # Revoke the login whatever happened, then tell the dead man's switch.
  if [ -s "$token_header" ]; then
    curl -fsS --max-time 10 -X POST -H @"$token_header" "$ADDR/v1/auth/token/revoke-self" > /dev/null 2>&1 || true
  fi
  rm -rf "$work"
  if [ -n "$PING" ]; then
    if $done_ok; then
      curl -fsS --max-time 10 --retry 3 "$PING" > /dev/null || true
    else
      curl -fsS --max-time 10 --retry 3 "$PING/fail" > /dev/null || true
    fi
  fi
}
trap finish EXIT

role_id_file="$LOGIN_DIR/openbao-backup-role-id"
secret_id_file="$LOGIN_DIR/openbao-backup-secret-id"
for f in "$role_id_file" "$secret_id_file"; do
  [ -s "$f" ] || { echo "$f is missing or empty; see the README, OpenBao." >&2; exit 1; }
done

# Log in. The role and secret IDs go on standard input and the token into a header file, so none of
# them shows in the process list.
printf '{"role_id":"%s","secret_id":"%s"}' "$(tr -d '\r\n' < "$role_id_file")" "$(tr -d '\r\n' < "$secret_id_file")" |
  curl -fsS --max-time 10 -X POST --data @- "$ADDR/v1/auth/approle/login" > "$work/login.json" ||
  { echo "OpenBao refused the openbao-backup login (is it running and unsealed?)." >&2; exit 1; }
python3 -c 'import json,sys; print("X-Vault-Token: " + json.load(open(sys.argv[1]))["auth"]["client_token"])' \
  "$work/login.json" > "$token_header"
rm -f "$work/login.json"

name="openbao-$(date -u +%Y-%m-%dT%H%M%SZ).snap"
curl -fsS --max-time 120 -H @"$token_header" -o "$work/$name" "$ADDR/v1/sys/storage/raft/snapshot" ||
  { echo "OpenBao refused the snapshot request." >&2; exit 1; }
[ -s "$work/$name" ] || { echo "OpenBao returned an empty snapshot." >&2; exit 1; }
# A Raft snapshot is a gzipped tar; anything else (an error page) isn't a snapshot.
gzip -t "$work/$name" 2> /dev/null || { echo "What OpenBao returned isn't a snapshot." >&2; exit 1; }
mv "$work/$name" "$DIR/$name"
echo "Saved $DIR/$name ($(stat -c %s "$DIR/$name") bytes)."

# Keep the newest $KEEP.
find "$DIR" -maxdepth 1 -name 'openbao-*.snap' -printf '%f\n' | sort | head -n -"$KEEP" | while read -r old; do
  rm -f "${DIR:?}/$old"
done

if [ -n "$REMOTE" ]; then
  [ -r "$RCLONE_CONFIG" ] || { echo "$RCLONE_CONFIG isn't readable; can't copy to $REMOTE." >&2; exit 1; }
  docker run --rm --network host \
    -v "$RCLONE_CONFIG:/config/rclone/rclone.conf:ro" -v "$DIR:/data:ro" \
    rclone/rclone:1.68.2 copyto "/data/$name" "$REMOTE/$name" --quiet ||
    { echo "Copying $name to $REMOTE failed; the local copy is kept." >&2; exit 1; }
  echo "Copied it to $REMOTE."
fi

done_ok=true
