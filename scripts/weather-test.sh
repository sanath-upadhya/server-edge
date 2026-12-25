#!/bin/bash
# Checks scripts/weather.sh against a stand-in for the National Weather Service: a small Python
# server that answers each station with a file the test writes. CI runs it; it also runs anywhere
# with Python 3 and curl.
set -euo pipefail

src=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
pid=
cleanup() {
  [ -z "$pid" ] || kill "$pid" 2> /dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

port=18429
cat > "$work/nws.py" << 'PY'
import http.server, os, sys
work = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(work + "/requests", "a") as f:
            f.write(self.path + " " + (self.headers.get("User-Agent") or "") + "\n")
        parts = self.path.split("/")
        name = work + "/" + (parts[2] if len(parts) > 2 else "none")
        found = os.path.exists(name)
        out = open(name, "rb").read() if found else b"{}"
        self.send_response(200 if found else 404)
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
    def log_message(self, *a):
        pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[2])), H).serve_forever()
PY
python3 "$work/nws.py" "$work" "$port" &
pid=$!
for _ in $(seq 1 50); do
  curl -s --noproxy "*" -o /dev/null "http://127.0.0.1:$port/" 2> /dev/null && break
  sleep 0.1
done

export no_proxy="*" NO_PROXY="*"
export WEATHER_URL=http://127.0.0.1:$port WEATHER_STATE=$work/state
WEATHER_NOW=$(date -u -d 2026-12-25T03:20:00Z +%s)
export WEATHER_NOW
json=$work/state/public/weather.json
fail() { echo "FAIL: $*"; cat "$json" 2> /dev/null || true; exit 1; }
pass() { echo "ok: $*"; }
reading() { # station, description as JSON, time
  printf '{\n "id": "x",\n "properties": {\n  "station": "%s",\n  "timestamp": "%s",\n  "rawMessage": "",\n  "textDescription": %s,\n  "presentWeather": []\n }\n}\n' \
    "$1" "${3:-2026-12-25T02:51:00+00:00}" "$2" > "$work/$1"
}
run() { "$src/scripts/weather.sh" > /dev/null 2>&1; }
gives() { # description, sky, fall, strength, fog, storm
  reading KNYC "\"$1\""
  run || fail "$1: the run failed"
  local want="{\"updated\":\"2026-12-25T02:51:00Z\",\"sky\":\"$2\",\"fall\":\"$3\",\"strength\":$4,\"fog\":$5,\"storm\":$6}"
  [ "$(cat "$json")" = "$want" ] || fail "$1: should be $want"
  pass "$1"
}

gives "Clear" clear none 0 false false
gives "Fair" clear none 0 false false
gives "A Few Clouds" some none 0 false false
gives "Partly Cloudy" some none 0 false false
gives "Mostly Clear" some none 0 false false
gives "Mostly Cloudy" cloudy none 0 false false
gives "Cloudy" cloudy none 0 false false
gives "Overcast" cloudy none 0 false false
gives "Light Rain" cloudy rain 1 false false
gives "Rain and Fog/Mist" cloudy rain 2 true false
gives "Heavy Rain" cloudy rain 3 false false
gives "Light Drizzle" cloudy rain 1 false false
gives "Thunderstorms and Heavy Rain" cloudy rain 3 false true
gives "Light Snow" cloudy snow 1 false false
gives "Heavy Snow and Fog" cloudy snow 3 true false
gives "Light Freezing Rain" cloudy mix 1 false false
gives "Rain and Snow" cloudy mix 2 false false
gives "Fog/Mist" clear none 0 true false

grep -qF '/stations/KNYC/observations/latest skyline-weather/' "$work/requests" \
  || fail "asks for the wrong thing: $(head -1 "$work/requests")"
pass "asks for the latest reading and says who it is"

reading KNYC null
reading KLGA '"Snow"'
run || fail "should use the next station"
grep -qF '"fall":"snow"' "$json" || fail "should have LaGuardia's snow"
pass "an empty reading: uses the next station"

reading KNYC '"Clear"' 2026-12-24T20:00:00+00:00
reading KLGA '"Heavy Rain"'
run || fail "should use the next station"
grep -qF '"fall":"rain"' "$json" || fail "should have LaGuardia's rain"
pass "an old reading: uses the next station"

before=$(cat "$json")
rm "$work/KNYC" "$work/KLGA"
export WEATHER_STATIONS="KNYC KLGA"
if run; then fail "a run with no reading should fail"; fi
[ "$(cat "$json")" = "$before" ] || fail "a failed run changed weather.json"
pass "no usable reading: fails and changes nothing"

echo "All weather checks passed."
