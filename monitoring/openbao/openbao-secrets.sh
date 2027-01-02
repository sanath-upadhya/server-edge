#!/bin/sh
# Copies this app's secrets from the server's shared OpenBao into files, one secret per file, for
# the app's containers to read at /run/secrets. It runs in a one-off container from the
# openbao/openbao image (service secrets-init in docker-compose.openbao.yml), as root so it can
# give each file to the user the app runs as.
#
# OpenBao runs in the server-edge repo (its README, "OpenBao") and is reached on the Docker network
# `openbao`. This app logs in with its own AppRole, whose policy lets it read only its own secret,
# and the login is revoked again at the end. Secret values are never printed.
#
# Settings (environment):
#   BAO_ADDR               default http://openbao:8200
#   OPENBAO_ROLE           the AppRole; its login is read from $OPENBAO_LOGIN_DIR/<role>-role-id and
#                          <role>-secret-id (a root-only folder on the server, mounted read-only)
#   OPENBAO_LOGIN_DIR      default /login
#   OPENBAO_SECRET_PATH    e.g. secret/churn
#   OPENBAO_FILES          space-separated field=FILE pairs: the field in that secret, and the file
#                          name to write it to. FILE ending in ? is optional: a field that isn't
#                          there removes the file instead of failing.
#   OPENBAO_FILE_OWNER     uid:gid that owns the files (mode 400), default 10001:10001
#   OPENBAO_OUT_DIR        default /secrets (a Docker volume)
#   OPENBAO_WAIT_SECONDS   how long to wait for OpenBao to be unsealed, default 90
set -eu

BAO_ADDR=${BAO_ADDR:-http://openbao:8200}
export BAO_ADDR
ROLE=${OPENBAO_ROLE:?Set OPENBAO_ROLE}
SECRET=${OPENBAO_SECRET_PATH:?Set OPENBAO_SECRET_PATH}
FILES=${OPENBAO_FILES:?Set OPENBAO_FILES}
OWNER=${OPENBAO_FILE_OWNER:-10001:10001}
LOGIN=${OPENBAO_LOGIN_DIR:-/login}
OUT=${OPENBAO_OUT_DIR:-/secrets}
WAIT=${OPENBAO_WAIT_SECONDS:-90}

for f in "$LOGIN/$ROLE-role-id" "$LOGIN/$ROLE-secret-id"; do
  if [ ! -s "$f" ]; then
    echo "ERROR: $f (on the server: the login folder) is missing or empty." >&2
    echo "It's made by the OpenBao root session; see this repository's docs, OpenBao." >&2
    exit 1
  fi
done

# OpenBao comes up sealed after a restart; server-edge's openbao-unseal.timer opens it within a
# minute. bao status exits 0 only when it answers and is unsealed.
waited=0
until bao status > /dev/null 2>&1; do
  if [ "$waited" -ge "$WAIT" ]; then
    echo "ERROR: OpenBao at $BAO_ADDR didn't answer unsealed within ${WAIT}s. On the server, check" >&2
    echo "server-edge's OpenBao: journalctl -u openbao-unseal -n 20" >&2
    exit 1
  fi
  [ "$waited" -eq 0 ] && echo "Waiting for OpenBao ..."
  sleep 1
  waited=$((waited + 1))
done

# The role and secret IDs go on standard input, never as arguments.
BAO_TOKEN=$(printf '{"role_id":"%s","secret_id":"%s"}' \
  "$(tr -d '\r\n' < "$LOGIN/$ROLE-role-id")" "$(tr -d '\r\n' < "$LOGIN/$ROLE-secret-id")" |
  bao write -field=token auth/approle/login -) || {
  echo "ERROR: OpenBao refused the $ROLE login." >&2
  exit 1
}
export BAO_TOKEN
trap 'bao token revoke -self > /dev/null 2>&1 || true' EXIT

umask 077
mkdir -p "$OUT"
written=0
for pair in $FILES; do
  field=${pair%%=*}
  file=${pair#*=}
  optional=false
  case "$file" in *\?) optional=true; file=${file%\?} ;; esac
  if ! value=$(bao kv get -field="$field" "$SECRET" 2> /dev/null) || [ -z "$value" ]; then
    if $optional; then
      rm -f "$OUT/$file"
      continue
    fi
    echo "ERROR: $SECRET has no value for $field." >&2
    exit 1
  fi
  printf '%s' "$value" > "$OUT/.$file.new"
  chown "$OWNER" "$OUT/.$file.new"
  chmod 400 "$OUT/.$file.new"
  mv -f "$OUT/.$file.new" "$OUT/$file"
  written=$((written + 1))
done
unset value
echo "Wrote $written secret file(s) from $SECRET."
