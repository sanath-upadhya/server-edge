#!/bin/bash
# Checks openbao/docker-compose.yml, openbao/config and the two OpenBao scripts against a real,
# throwaway OpenBao: starts it from the compose file on its own network and volume, checks
# openbao-unseal.sh leaves an empty one alone, initialises it, then checks the unseal script opens
# it (also after a restart) and openbao-snapshot.sh saves a snapshot with a snapshot-only AppRole.
# CI runs it; it needs Docker and port 127.0.0.1:8200 free. It never touches the server's volume.
set -euo pipefail

src=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
export OPENBAO_NETWORK=openbao-test OPENBAO_DATA_VOLUME=openbao-test-data
compose() { docker compose -p openbao-test -f "$src/openbao/docker-compose.yml" "$@"; }
cleanup() {
  compose down --timeout 5 > /dev/null 2>&1 || true
  docker volume rm "$OPENBAO_DATA_VOLUME" > /dev/null 2>&1 || true
  docker network rm "$OPENBAO_NETWORK" > /dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; compose logs --tail 50 >&2 || true; exit 1; }
ok() { echo "ok: $*"; }
json() { python3 -c 'import json,sys; d=json.load(sys.stdin)
for k in sys.argv[1].split("."): d=d[int(k)] if k.isdigit() else d[k]
print(d)' "$1"; }

ADDR=http://127.0.0.1:8200
export OPENBAO_ADDR=$ADDR OPENBAO_UNSEAL_KEY_FILE="$work/unseal-key"
wait_up() {
  for _ in $(seq 60); do curl -fs "$ADDR/v1/sys/seal-status" > /dev/null 2>&1 && return; sleep 1; done
  fail "OpenBao didn't answer within a minute"
}

docker network create "$OPENBAO_NETWORK" > /dev/null
docker volume create "$OPENBAO_DATA_VOLUME" > /dev/null
compose up -d --quiet-pull
wait_up
ok "starts from openbao/docker-compose.yml with openbao/config"

"$src/scripts/openbao-unseal.sh" 2> "$work/err" && fail "the unseal script should refuse an empty OpenBao"
grep -q "isn't initialised" "$work/err" || fail "unexpected message: $(cat "$work/err")"
[ "$(curl -fsS "$ADDR/v1/sys/seal-status" | json initialized)" = False ] || fail "the unseal script initialised OpenBao"
ok "the unseal script leaves an empty OpenBao alone"

curl -fsS -X PUT --data '{"secret_shares":1,"secret_threshold":1}' "$ADDR/v1/sys/init" > "$work/init.json"
json keys_base64.0 < "$work/init.json" > "$work/unseal-key"
root=$(json root_token < "$work/init.json")
rm -f "$work/init.json"

out=$("$src/scripts/openbao-unseal.sh")
[ "$out" = "Unsealed OpenBao." ] || fail "expected 'Unsealed OpenBao.', got '$out'"
[ "$(curl -fsS "$ADDR/v1/sys/seal-status" | json sealed)" = False ] || fail "still sealed"
ok "the unseal script opens it"

# A snapshot-only AppRole, like the server's openbao-backup.
api() { curl -fsS -H "X-Vault-Token: $root" "$@"; }
api -X POST --data '{"type":"approle"}' "$ADDR/v1/sys/auth/approle" > /dev/null
api -X PUT --data '{"policy":"path \"sys/storage/raft/snapshot\" { capabilities = [\"read\"] }"}' \
  "$ADDR/v1/sys/policies/acl/openbao-backup" > /dev/null
api -X POST --data '{"token_policies":["openbao-backup"],"token_ttl":"10m"}' \
  "$ADDR/v1/auth/approle/role/openbao-backup" > /dev/null
api "$ADDR/v1/auth/approle/role/openbao-backup/role-id" | json data.role_id > "$work/openbao-backup-role-id"
api -X POST "$ADDR/v1/auth/approle/role/openbao-backup/secret-id" | json data.secret_id > "$work/openbao-backup-secret-id"

mkdir -p "$work/snaps"
OPENBAO_LOGIN_DIR="$work" OPENBAO_SNAPSHOT_DIR="$work/snaps" "$src/scripts/openbao-snapshot.sh"
snap=$(find "$work/snaps" -name 'openbao-*.snap' | head -1)
[ -n "$snap" ] || fail "no snapshot saved"
grep -q state.bin <<< "$(tar -tzf "$snap")" || fail "the snapshot has no state.bin"
ok "the snapshot script saves a real snapshot with a snapshot-only login"

compose restart openbao > /dev/null
wait_up
[ "$(curl -fsS "$ADDR/v1/sys/seal-status" | json sealed)" = True ] || fail "expected it sealed after a restart"
"$src/scripts/openbao-unseal.sh" > /dev/null
[ "$(curl -fsS "$ADDR/v1/sys/seal-status" | json sealed)" = False ] || fail "not unsealed after a restart"
ok "unseals again after a restart, with the same data"

echo "All live OpenBao checks passed."
