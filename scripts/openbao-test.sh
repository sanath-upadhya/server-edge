#!/bin/bash
# Checks scripts/openbao-unseal.sh and scripts/openbao-snapshot.sh against a stand-in for OpenBao:
# a small Python server that answers the few API calls they make, with a state file the test sets.
# CI runs it; it also runs anywhere with Python 3, curl and gzip (no Docker, no OpenBao).
set -euo pipefail

src=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
pid=
cleanup() {
  [ -z "$pid" ] || kill "$pid" 2> /dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

port=18200
cat > "$work/bao.py" << 'PY'
import gzip, http.server, io, json, os, sys, tarfile
work = sys.argv[1]
def state():
    return json.load(open(work + "/state.json"))
def save(s):
    json.dump(s, open(work + "/state.json", "w"))
def log(line):
    with open(work + "/calls", "a") as f:
        f.write(line + "\n")
class H(http.server.BaseHTTPRequestHandler):
    def reply(self, code, body, ctype="application/json"):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}")
    def token_ok(self):
        return self.headers.get("X-Vault-Token") == "s.backup-token"
    def do_GET(self):
        s = state()
        log("GET " + self.path)
        if self.path == "/v1/sys/seal-status":
            return self.reply(200, {"initialized": s["initialized"], "sealed": s["sealed"]})
        if self.path == "/v1/sys/storage/raft/snapshot":
            if not self.token_ok():
                return self.reply(403, {"errors": ["permission denied"]})
            buf = io.BytesIO()
            with tarfile.open(fileobj=buf, mode="w:gz") as t:
                data = b"raft snapshot"
                info = tarfile.TarInfo("state.bin"); info.size = len(data)
                t.addfile(info, io.BytesIO(data))
            return self.reply(200, buf.getvalue(), "application/octet-stream")
        self.reply(404, {"errors": []})
    def do_PUT(self):
        s = state()
        if self.path == "/v1/sys/unseal":
            key = self.body().get("key")
            log("PUT /v1/sys/unseal key=" + ("right" if key == "the-unseal-key" else "wrong"))
            if key == "the-unseal-key":
                s["sealed"] = False; save(s)
                return self.reply(200, {"sealed": False})
            return self.reply(400, {"errors": ["invalid key"]})
        self.reply(404, {"errors": []})
    def do_POST(self):
        log("POST " + self.path)
        if self.path == "/v1/auth/approle/login":
            b = self.body()
            if b.get("role_id") == "backup-role" and b.get("secret_id") == "backup-secret":
                return self.reply(200, {"auth": {"client_token": "s.backup-token"}})
            return self.reply(400, {"errors": ["invalid role or secret ID"]})
        if self.path == "/v1/auth/token/revoke-self":
            log("revoked " + ("right" if self.token_ok() else "wrong"))
            return self.reply(204, b"")
        self.reply(404, {"errors": []})
    def log_message(self, *a):
        pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[2])), H).serve_forever()
PY

set_state() { printf '{"initialized": %s, "sealed": %s}' "$1" "$2" > "$work/state.json"; }
set_state true true
python3 "$work/bao.py" "$work" "$port" &
pid=$!
for _ in $(seq 50); do curl -fs "http://127.0.0.1:$port/v1/sys/seal-status" > /dev/null 2>&1 && break; sleep 0.1; done

export OPENBAO_ADDR="http://127.0.0.1:$port"
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

# --- unseal ---------------------------------------------------------------------------------------
mkdir -p "$work/keys"
printf 'the-unseal-key\n' > "$work/keys/unseal-key"
export OPENBAO_UNSEAL_KEY_FILE="$work/keys/unseal-key"

out=$("$src/scripts/openbao-unseal.sh")
[ "$out" = "Unsealed OpenBao." ] || fail "sealed: expected 'Unsealed OpenBao.', got '$out'"
grep -q 'key=right' "$work/calls" || fail "the key wasn't sent"
grep -q 'the-unseal-key' <<< "$out" && fail "the key was printed"
ok "unseals a sealed OpenBao"

: > "$work/calls"
out=$("$src/scripts/openbao-unseal.sh")
[ -z "$out" ] || fail "unsealed: expected no output, got '$out'"
grep -q unseal "$work/calls" && fail "sent the key to an unsealed OpenBao"
ok "does nothing when already unsealed"

set_state true true
printf 'not-the-key\n' > "$work/keys/unseal-key"
"$src/scripts/openbao-unseal.sh" 2> "$work/err" && fail "a wrong key should fail"
grep -q 'refused' "$work/err" || fail "wrong key: unexpected message: $(cat "$work/err")"
ok "fails on a wrong key"

rm -f "$work/keys/unseal-key"
"$src/scripts/openbao-unseal.sh" 2> "$work/err" && fail "a missing key should fail"
grep -q 'missing' "$work/err" || fail "missing key: unexpected message"
ok "fails with no key file"

set_state false true
printf 'the-unseal-key\n' > "$work/keys/unseal-key"
: > "$work/calls"
"$src/scripts/openbao-unseal.sh" 2> "$work/err" && fail "an uninitialised OpenBao should fail"
grep -q "isn't initialised" "$work/err" || fail "uninitialised: unexpected message"
grep -q 'PUT' "$work/calls" && fail "tried to unseal or initialise an uninitialised OpenBao"
ok "never touches an uninitialised OpenBao"

OPENBAO_ADDR="http://127.0.0.1:1" "$src/scripts/openbao-unseal.sh" || fail "OpenBao not answering should exit 0"
ok "quiet when OpenBao isn't running"

# --- snapshot -------------------------------------------------------------------------------------
set_state true false
printf 'backup-role\n' > "$work/keys/openbao-backup-role-id"
printf 'backup-secret\n' > "$work/keys/openbao-backup-secret-id"
export OPENBAO_LOGIN_DIR="$work/keys" OPENBAO_SNAPSHOT_DIR="$work/snaps" OPENBAO_SNAPSHOT_KEEP=3
mkdir -p "$work/snaps"
for d in 01 02 03; do : > "$work/snaps/openbao-2026-01-${d}T034000Z.snap"; done

: > "$work/calls"
out=$("$src/scripts/openbao-snapshot.sh")
grep -q '^Saved ' <<< "$out" || fail "snapshot: unexpected output '$out'"
newest=$(find "$work/snaps" -name 'openbao-*.snap' -printf '%f\n' | sort | tail -1)
gzip -t "$work/snaps/$newest" || fail "the saved snapshot isn't gzip"
[ "$(stat -c %a "$work/snaps/$newest")" = 600 ] || fail "the snapshot isn't mode 600"
[ "$(find "$work/snaps" -name 'openbao-*.snap' | wc -l)" = 3 ] || fail "didn't keep exactly 3"
[ -e "$work/snaps/openbao-2026-01-01T034000Z.snap" ] && fail "the oldest wasn't removed"
grep -q 'revoked right' "$work/calls" || fail "the login wasn't revoked"
grep -q 'backup-token\|backup-secret' <<< "$out" && fail "a secret was printed"
ok "saves a snapshot, keeps the newest 3, revokes the login"

printf 'wrong-secret\n' > "$work/keys/openbao-backup-secret-id"
"$src/scripts/openbao-snapshot.sh" 2> "$work/err" && fail "a bad login should fail"
grep -q 'refused the openbao-backup login' "$work/err" || fail "bad login: unexpected message"
ok "fails on a bad login"

rm -f "$work/keys/openbao-backup-secret-id"
"$src/scripts/openbao-snapshot.sh" 2> "$work/err" && fail "a missing login should fail"
grep -q 'missing' "$work/err" || fail "missing login: unexpected message"
ok "fails with no login files"

echo "All OpenBao script checks passed."
