#!/bin/bash
# Checks scripts/uptime-history.sh against a stand-in for VictoriaMetrics: a small Python server
# that answers /api/v1/export/csv with a file the test writes. CI runs it; it also runs anywhere
# with Python 3 and curl (no Docker).
set -euo pipefail

src=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
pid=
cleanup() {
  [ -z "$pid" ] || kill "$pid" 2> /dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

port=18428
cat > "$work/vm.py" << 'PY'
import http.server, sys, urllib.parse
work = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        with open(work + "/request", "w") as f:
            f.write(self.path + "\n")
            for k, v in urllib.parse.parse_qsl(body.decode()):
                f.write(k + "=" + v + "\n")
        try:
            out = open(work + "/export.csv", "rb").read()
        except FileNotFoundError:
            out = b""
        self.send_response(200)
        self.send_header("Content-Type", "text/csv")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
    def log_message(self, *a):
        pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[2])), H).serve_forever()
PY
python3 "$work/vm.py" "$work" "$port" &
pid=$!
for _ in $(seq 1 50); do
  curl -s --noproxy "*" -o /dev/null -X POST "http://127.0.0.1:$port/" 2> /dev/null && break
  sleep 0.1
done

# A fake docker: the Hold'em app's victoriametrics container is at 127.0.0.1 (the stand-in), as
# long as $work/vm-running exists.
mkdir -p "$work/bin"
cat > "$work/bin/docker" << 'SH'
#!/bin/bash
case "$1 $*" in
  "ps "*label=com.docker.compose.project=holdem*label=com.docker.compose.service=victoriametrics*)
    [ ! -e "$WORK/vm-running" ] || echo abc123 ;;
  "inspect "*abc123) echo "127.0.0.1 " ;;
  *) echo "unexpected: docker $*" >&2; exit 1 ;;
esac
SH
chmod +x "$work/bin/docker"
export PATH="$work/bin:$PATH" WORK=$work UPTIME_VM_PORT=$port
touch "$work/vm-running"

export UPTIME_STATE=$work/state
json=$work/state/public/uptime.json
fail() { echo "FAIL: $*"; cat "$json" 2> /dev/null || true; exit 1; }
pass() { echo "ok: $*"; }
has() { grep -qF "$1" "$json" || fail "uptime.json should have $1"; }
hasnt() { ! grep -qF "$1" "$json" || fail "uptime.json shouldn't have $1"; }

# "Today" is 2026-12-24 (day 20811), 18:00 UTC.
d24=$((20811 * 86400)) d23=$((20810 * 86400)) d22=$((20809 * 86400))
now=$((d24 + 18 * 3600))
{
  # Dec 22: Hold'em passed all 4 checks.
  for t in 0 30 60 90; do echo "site,$((d22 + t)),1"; done
  # Dec 23: Hold'em passed 3 of 4; Churn of Ages 2 of 2.
  for t in 0 30 60; do echo "site,$((d23 + t)),1"; done
  echo "site,$((d23 + 90)),0"
  echo "\"churn\",$((d23 + 10)),1"
  echo "churn,$((d23 + 40)),1"
  # Dec 23: Cricket Predictor 1 of 2; today Mind Palace 1 of 1.
  echo "cricket,$((d23 + 5)),1"
  echo "cricket,$((d23 + 35)),0"
  echo "mind,$((d24 + 15)),1"
  # Today: one moment from two series, one failed and one passed: counts once, as passed.
  echo "site,$((d24 + 0)),0"
  echo "site,$((d24 + 0)),1"
  echo "site,$((d24 + 30)),1"
  # Ignored: other probes, values that aren't numbers, checks before the window or in the future.
  echo "openbao,$((d24 + 60)),1"
  echo "site,$((d24 + 90)),NaN"
  echo "site,$((d24 - 40 * 86400)),1"
  echo "site,$((d24 + 2 * 86400)),1"
} > "$work/export.csv"
UPTIME_NOW=$now "$src/scripts/uptime-history.sh" > /dev/null || fail "first run"
has '"updated":"2026-12-24T18:00:00Z"'
has '"last":"2026-12-24"'
has '"days":90'
has '"poker":{"2026-12-22":[4,4],"2026-12-23":[3,4],"2026-12-24":[2,2]}'
has '"churn":{"2026-12-23":[2,2]}'
has '"cricket":{"2026-12-23":[1,2]}'
has '"mind":{"2026-12-24":[1,1]}'
python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$json" || fail "uptime.json isn't valid JSON"
pass "counts checks per app and day, once per moment, and ignores the rest"

req=$(cat "$work/request")
grep -qxF 'match[]=probe_success{job="probe",probe=~"site|churn|cricket|mind"}' <<< "$req" \
  || fail "asks for the wrong series: $req"
grep -qxF "start=$((d24 - 28 * 86400))" <<< "$req" || fail "should read from midnight 28 days ago: $req"
grep -qx '/api/v1/export/csv' <<< "$req" || fail "wrong path: $req"
grep -qxF "format=probe,__timestamp__:unix_s,__value__" <<< "$req" || fail "wrong format: $req"
pass "reads the last 28 days of the four app probes"

# Two days later VictoriaMetrics has lost Dec 22 and has fewer checks for Dec 23: what was counted
# stays; Dec 24 grows.
now2=$((now + 2 * 86400))
{
  echo "site,$((d23 + 0)),1"
  for t in 0 30 60 120; do echo "site,$((d24 + t)),1"; done
} > "$work/export.csv"
UPTIME_NOW=$now2 "$src/scripts/uptime-history.sh" > /dev/null || fail "second run"
has '"poker":{"2026-12-22":[4,4],"2026-12-23":[3,4],"2026-12-24":[4,4]}'
has '"last":"2026-12-26"'
pass "keeps what VictoriaMetrics lost, and a day with more checks replaces it"

# Its container not running: the run fails and changes nothing.
before=$(cat "$json")
rm "$work/vm-running"
if UPTIME_NOW=$now2 "$src/scripts/uptime-history.sh" > /dev/null 2>&1; then
  fail "a run with no VictoriaMetrics container should fail"
fi
[ "$(cat "$json")" = "$before" ] || fail "a failed run changed uptime.json"
touch "$work/vm-running"
pass "no VictoriaMetrics container: fails and changes nothing"

# UPTIME_VM_URL skips Docker.
PATH="/usr/bin:/bin" UPTIME_VM_URL=http://127.0.0.1:$port UPTIME_NOW=$now2 \
  "$src/scripts/uptime-history.sh" > /dev/null || fail "UPTIME_VM_URL should work without docker"
pass "UPTIME_VM_URL overrides finding the container"

# VictoriaMetrics down: the run fails and changes nothing.
before=$(cat "$json")
kill "$pid"; wait "$pid" 2> /dev/null || true; pid=
if UPTIME_NOW=$now2 "$src/scripts/uptime-history.sh" > /dev/null 2>&1; then
  fail "a run with VictoriaMetrics down should fail"
fi
[ "$(cat "$json")" = "$before" ] || fail "a failed run changed uptime.json"
pass "VictoriaMetrics down: fails and changes nothing"

# 90 days on, Dec 22 has dropped off the page; Dec 23 is the 90th day back.
python3 "$work/vm.py" "$work" "$port" &
pid=$!
sleep 0.5
: > "$work/export.csv"
UPTIME_NOW=$((d23 + 89 * 86400 + 60)) "$src/scripts/uptime-history.sh" > /dev/null || fail "late run"
hasnt '2026-12-22'
has '"2026-12-23":[3,4]'
UPTIME_NOW=$((d24 + 90 * 86400 + 60)) "$src/scripts/uptime-history.sh" > /dev/null || fail "later run"
has '"apps":{"poker":{},"churn":{},"cricket":{},"mind":{}}'
pass "keeps 90 days"

# Switched off on purpose (App controls): those checks aren't counted, passed or not. Churn of
# Ages is still off (no end time).
export UPTIME_STATE=$work/state-switch
json=$work/state-switch/public/uptime.json
printf 'poker\t%d\t%d\nchurn\t%d\t\nmind\t%d\t\n' $((d24 + 20)) $((d24 + 70)) $((d24 + 50)) $((d24 + 30)) > "$work/periods.tsv"
{
  echo "site,$((d24 + 0)),1"
  echo "site,$((d24 + 30)),0"
  echo "site,$((d24 + 60)),0"
  echo "site,$((d24 + 90)),1"
  echo "churn,$((d24 + 10)),1"
  echo "churn,$((d24 + 100)),0"
  echo "mind,$((d24 + 10)),1"
  echo "mind,$((d24 + 40)),0"
} > "$work/export.csv"
UPTIME_SWITCH_PERIODS=$work/periods.tsv UPTIME_NOW=$now "$src/scripts/uptime-history.sh" > /dev/null \
  || fail "run with switched-off periods"
has '"poker":{"2026-12-24":[2,2]}'
has '"churn":{"2026-12-24":[1,1]}'
has '"mind":{"2026-12-24":[1,1]}'
pass "leaves out the times an app was switched off"

echo "All uptime history checks passed."
