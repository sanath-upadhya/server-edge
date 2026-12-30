#!/bin/bash
# Starts Caddy with this repository's site files, in front of stand-ins for the apps, and checks
# that every name answers as it should. CI runs it; it also runs anywhere with Docker and free
# ports 18080, 18443, 3000, 3200, 3300, 3400, 3500 and 3600 (not on the server, where those are
# the apps', the contact form's sender's and App controls').
#
# It uses the image docker-compose.yml names (Caddy with the rate limit plugin, image/Dockerfile),
# and builds it first if it isn't there: `docker compose build caddy` rebuilds it after a change.
#
# Same site files as production, but with Caddy's own internal certificates instead of Let's
# Encrypt's (local_certs), so nothing is asked of Let's Encrypt, and on ports 18080 and 18443
# instead of 80 and 443 (GitHub's runners already use 443).
set -euo pipefail

cd "$(dirname "$0")/.."
export COMPOSE_FILE=docker-compose.yml
unset COMPOSE_PROJECT_NAME

image=$(docker compose config --images)
docker image inspect "$image" > /dev/null 2>&1 || docker compose build caddy
work=$(mktemp -d)
name="server-edge-smoke-$$"
pids=()
cleanup() {
  docker rm -f "$name" > /dev/null 2>&1 || true
  for pid in "${pids[@]}"; do kill "$pid" 2> /dev/null || true; done
  rm -rf "$work"
}
trap cleanup EXIT

# Stand-ins: Hold'em on 3000, Churn of Ages on 3200, Mind Palace on 3500, the personal site's public/ folder.
for app in poker:3000 churn:3200 mind:3500; do
  mkdir -p "$work/${app%%:*}"
  echo "stand-in ${app%%:*}" > "$work/${app%%:*}/index.html"
  python3 -m http.server "${app##*:}" --bind 127.0.0.1 --directory "$work/${app%%:*}" \
    > /dev/null 2>&1 &
  pids+=("$!")
done
# Hold'em's and Mind Palace's stand-ins answer /health; Churn's has none (a 404), so it counts as
# down. Nothing listens on 3400, so the Cricket Predictor is down too.
echo '{"status":"UP","components":{"db":"detail"}}' > "$work/poker/health"
echo '{"status":"UP"}' > "$work/mind/health"
mkdir -p "$work/site"
echo "personal site" > "$work/site/index.html"
echo "%PDF-1.4" > "$work/site/resume.pdf"
echo "page not found" > "$work/site/404.html"
echo "console.log(1)" > "$work/site/app.js"
echo "body{}" > "$work/site/app.css"
echo "font" > "$work/site/font.woff2"
mkdir -p "$work/uptime" "$work/weather"
echo '{"sky":"cloudy","fall":"snow"}' > "$work/weather/weather.json"
echo '{"updated":"2026-12-24T18:05:00Z","days":90,"last":"2026-12-24","apps":{"poker":{},"churn":{}}}' \
  > "$work/uptime/uptime.json"

cat > "$work/Caddyfile" <<'CADDY'
{
	admin off
	http_port 18080
	https_port 18443
	local_certs
	skip_install_trust
}

import /etc/caddy/sites/*.caddy
CADDY

docker run -d --name "$name" --network host \
  -v "$PWD/caddy/sites:/etc/caddy/sites:ro" \
  -v "$work/Caddyfile:/etc/caddy/Caddyfile:ro" \
  -v "$work/site:/srv/personal-website:ro" \
  -v "$work/uptime:/srv/uptime:ro" \
  -v "$work/weather:/srv/weather:ro" \
  "$image" > /dev/null

fail=0
check() {
  local what=$1 expected=$2 actual=$3
  if [[ "$actual" == *"$expected"* ]]; then
    echo "ok    $what"
  else
    echo "FAIL  $what: expected \"$expected\", got:"
    printf '%s\n' "$actual" | sed 's/^/        /'
    fail=1
  fi
}
get() { # host path [curl options]
  local host=$1 path=$2
  shift 2
  curl -sk --noproxy "*" --max-time 10 --resolve "$host:18443:127.0.0.1" "$@" \
    "https://$host:18443$path" 2>&1 || true
}

# Wait until Caddy answers (internal certificates are made on the first request).
for _ in $(seq 1 30); do
  [ "$(get poker.sanathupadhya.com / -o /dev/null -w '%{http_code}')" != 000 ] && break
  sleep 1
done

check "poker: forwards to the app on 3000" "stand-in poker" "$(get poker.sanathupadhya.com /)"
check "poker: HSTS" "strict-transport-security: max-age=31536000" \
  "$(get poker.sanathupadhya.com / -I | tr '[:upper:]' '[:lower:]')"
check "churn: forwards to the app on 3200" "stand-in churn" "$(get churn.sanathupadhya.com /)"
check "churn: HSTS" "strict-transport-security: max-age=31536000" \
  "$(get churn.sanathupadhya.com / -I | tr '[:upper:]' '[:lower:]')"
check "mind: forwards to the app on 3500" "stand-in mind" "$(get mind.sanathupadhya.com /)"
check "mind: HSTS" "strict-transport-security: max-age=31536000" \
  "$(get mind.sanathupadhya.com / -I | tr '[:upper:]' '[:lower:]')"
# The apps' protections (_app-security-headers.caddy). The stand-ins send none, so Caddy's defaults
# show; a real app's own values win. Caddy must never add a page policy of its own to an app.
for app in poker churn mind; do
  app_headers=$(get "$app.sanathupadhya.com" / -I | tr '[:upper:]' '[:lower:]')
  for h in "permissions-policy: camera=()" "x-content-type-options: nosniff" \
    "referrer-policy: strict-origin-when-cross-origin" "x-frame-options: deny"; do
    check "$app: ${h%%:*}" "$h" "$app_headers"
  done
  if grep -q '^content-security-policy' <<< "$app_headers"; then
    echo "FAIL  $app: Caddy added a Content-Security-Policy (the app's nginx owns it)"
    fail=1
  fi
done
check "personal site: files" "personal site" "$(get sanathupadhya.com /)"
check "personal site: missing page gets the 404 page" "page not found" \
  "$(get sanathupadhya.com /no/such/page)"
check "personal site: missing page has status 404" "404" \
  "$(get sanathupadhya.com /no/such/page -o /dev/null -w '%{http_code}')"
check "personal site: PDFs not indexed" "x-robots-tag: noindex" \
  "$(get sanathupadhya.com /resume.pdf -I | tr '[:upper:]' '[:lower:]')"
check "personal site: pages indexed" "200" "$(get sanathupadhya.com / -I | head -1)"
if grep -qi '^x-robots-tag' <<< "$(get sanathupadhya.com / -I)"; then
  echo "FAIL  personal site: the page itself has X-Robots-Tag"
  fail=1
fi
site_headers=$(get sanathupadhya.com / -I | tr '[:upper:]' '[:lower:]')
for h in "content-security-policy: default-src 'self'" "x-frame-options: deny" \
  "x-content-type-options: nosniff" "referrer-policy: strict-origin-when-cross-origin" \
  "permissions-policy: camera=()"; do
  check "personal site: ${h%%:*}" "$h" "$site_headers"
done
for p in / /index.html /app.js /app.css; do
  check "personal site: browsers check back for $p" "cache-control: no-cache" \
    "$(get sanathupadhya.com "$p" -I | tr '[:upper:]' '[:lower:]')"
done
if grep -qi '^cache-control' <<< "$(get sanathupadhya.com /font.woff2 -I)"; then
  echo "FAIL  personal site: fonts got a Cache-Control"
  fail=1
fi
check "personal site: protections on a missing page too" "x-content-type-options: nosniff" \
  "$(get sanathupadhya.com /no-such-page -I | tr '[:upper:]' '[:lower:]')"
pdf_headers=$(get sanathupadhya.com /resume.pdf -I | tr '[:upper:]' '[:lower:]')
check "personal site: PDFs get nosniff" "x-content-type-options: nosniff" "$pdf_headers"
if grep -q '^content-security-policy' <<< "$pdf_headers"; then
  echo "FAIL  personal site: PDFs have a Content-Security-Policy (it can upset PDF viewers)"
  fail=1
fi
check "status: poker up" '{"status":"up"}' "$(get sanathupadhya.com /status/poker)"
check "status: churn down when its health check fails" '{"status":"down"}' \
  "$(get sanathupadhya.com /status/churn)"
if grep -q 'components' <<< "$(get sanathupadhya.com /status/poker)"; then
  echo "FAIL  status: the app's own health answer got through"
  fail=1
fi
check "status: down is still a 200" "200" \
  "$(get sanathupadhya.com /status/churn -o /dev/null -w '%{http_code}')"
check "status: not cached" "cache-control: no-store" \
  "$(get sanathupadhya.com /status/poker -I | tr '[:upper:]' '[:lower:]')"
if grep -qi '^server: SimpleHTTP' <<< "$(get sanathupadhya.com /status/poker -D - -o /dev/null)"; then
  echo "FAIL  status: the app's response headers got through"
  fail=1
fi
check "status: other paths are the 404 page" "page not found" \
  "$(get sanathupadhya.com /status/other)"
check "uptime history: served" '"last":"2026-12-24"' "$(get sanathupadhya.com /status/uptime.json)"
uptime_headers=$(get sanathupadhya.com /status/uptime.json -I | tr '[:upper:]' '[:lower:]')
check "uptime history: JSON" "content-type: application/json" "$uptime_headers"
check "uptime history: cached for 5 minutes" "cache-control: public, max-age=300" "$uptime_headers"
check "uptime history: page protections" "x-content-type-options: nosniff" "$uptime_headers"
check "uptime history: only that one file" "page not found" "$(get sanathupadhya.com /uptime.json)"
rm "$work/uptime/uptime.json"
check "uptime history: before the first run, a 404" "404" \
  "$(get sanathupadhya.com /status/uptime.json -o /dev/null -w '%{http_code}')"
check "weather: served" '"fall":"snow"' "$(get sanathupadhya.com /weather.json)"
weather_headers=$(get sanathupadhya.com /weather.json -I | tr '[:upper:]' '[:lower:]')
check "weather: JSON" "content-type: application/json" "$weather_headers"
check "weather: cached for 5 minutes" "cache-control: public, max-age=300" "$weather_headers"
rm "$work/weather/weather.json"
check "weather: before the first run, an empty answer" "{} 200 application/json" \
  "$(get sanathupadhya.com /weather.json -w ' %{http_code} %{content_type}')"
check "www: HSTS and protections" "x-content-type-options: nosniff" \
  "$(get www.sanathupadhya.com / -I | tr '[:upper:]' '[:lower:]')"
check "www: redirects" "location: https://sanathupadhya.com/about?x=1" \
  "$(get www.sanathupadhya.com '/about?x=1' -I | tr '[:upper:]' '[:lower:]')"
check "http: redirects to https" "location: https://poker.sanathupadhya.com" \
  "$(curl -s --noproxy "*" --max-time 10 --resolve poker.sanathupadhya.com:18080:127.0.0.1 -I \
    http://poker.sanathupadhya.com:18080/ | tr '[:upper:]' '[:lower:]')"

# The contact form (/api/contact). First with no sender running: the page's script gets
# {"status":"unavailable"}, a browser without it goes to the "not sent" page.
post() { # [curl options]
  get sanathupadhya.com /api/contact -X POST -H "Content-Type: application/x-www-form-urlencoded" "$@"
}
check "contact: sender down, script gets unavailable" '{"status":"unavailable"}' \
  "$(post -H "Accept: application/json" --data "name=a")"
check "contact: sender down, status 503" "503" \
  "$(post -H "Accept: application/json" --data "name=a" -o /dev/null -w '%{http_code}')"
check "contact: sender down, no script goes to the not-sent page" "location: /contact/not-sent/" \
  "$(post --data "name=a" -D - -o /dev/null | tr '[:upper:]' '[:lower:]')"

# Then a stand-in sender on 3300 that answers with what it was sent.
cat > "$work/sender.py" <<'PY'
import http.server, json
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        out = json.dumps({"status": "failed" if b"fail" in body else "sent",
                          "cookie": self.headers.get("Cookie"),
                          "auth": self.headers.get("Authorization"),
                          "xff": self.headers.get("X-Forwarded-For"),
                          "length": len(body)}).encode()
        self.send_response(502 if b"fail" in body else 200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
    def log_message(self, *a):
        pass
http.server.HTTPServer(("127.0.0.1", 3300), H).serve_forever()
PY
python3 "$work/sender.py" &
pids+=("$!")
for _ in $(seq 1 20); do
  curl -s --noproxy "*" -o /dev/null http://127.0.0.1:3300/ 2> /dev/null && break
  sleep 0.2
done
answer=$(post -H "Accept: application/json" -H "Cookie: session=secret" -H "Authorization: Bearer x" \
  -H "X-Forwarded-For: 198.51.100.66" --data "name=Ada&message=hello")
check "contact: forwards to the sender" '"status": "sent"' "$answer"
check "contact: no cookies reach the sender" '"cookie": null' "$answer"
check "contact: no credentials reach the sender" '"auth": null' "$answer"
check "contact: the visitor's address, set by Caddy" '"xff": "127.0.0.1"' "$answer"
check "contact: the sender's own failure gets through" '"status": "failed"' \
  "$(post -H "Accept: application/json" --data "message=fail")"
check "contact: page protections on its answers" "x-content-type-options: nosniff" \
  "$(post -H "Accept: application/json" --data "name=a" -D - -o /dev/null | tr '[:upper:]' '[:lower:]')"
check "contact: posts over 16 KB are refused" "413" \
  "$(head -c 20000 /dev/zero | tr '\0' 'x' | post --data-binary @- -o /dev/null -w '%{http_code}')"
check "contact: only /api/contact goes to the sender" "page not found" \
  "$(get sanathupadhya.com /api/other)"

# The other two apps' status checks.
check "status: mind up" '{"status":"up"}' "$(get sanathupadhya.com /status/mind)"
check "status: cricket down when nothing answers" '{"status":"down"}' "$(get sanathupadhya.com /status/cricket)"

# App controls (/api/apps, app-switch on 3600). First with nothing there.
check "apps: switch down, unavailable" '{"status":"unavailable"}' "$(get sanathupadhya.com /api/apps/state)"
check "apps: switch down, status 503" "503" \
  "$(get sanathupadhya.com /api/apps/state -o /dev/null -w '%{http_code}')"
# Then a stand-in that answers with what it was sent.
cat > "$work/switch.py" <<'PY'
import http.server, json
class H(http.server.BaseHTTPRequestHandler):
    def answer(self):
        out = json.dumps({"path": self.path, "method": self.command,
                          "cookie": self.headers.get("Cookie"),
                          "auth": self.headers.get("Authorization"),
                          "xff": self.headers.get("X-Forwarded-For")}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
    do_GET = do_POST = answer
    def log_message(self, *a):
        pass
http.server.HTTPServer(("127.0.0.1", 3600), H).serve_forever()
PY
python3 "$work/switch.py" &
pids+=("$!")
for _ in $(seq 1 20); do
  curl -s --noproxy "*" -o /dev/null http://127.0.0.1:3600/ 2> /dev/null && break
  sleep 0.2
done
check "apps: forwards the public state" '"path": "/api/apps/state"' "$(get sanathupadhya.com /api/apps/state)"
answer=$(get sanathupadhya.com /api/apps/poker/stop -X POST -H "Authorization: Bearer t0ken" \
  -H "Cookie: session=secret" -H "X-Forwarded-For: 198.51.100.66")
check "apps: forwards a switch" '"method": "POST"' "$answer"
check "apps: the owner's token reaches the switch" '"auth": "Bearer t0ken"' "$answer"
check "apps: no cookies reach the switch" '"cookie": null' "$answer"
check "apps: the visitor's address, set by Caddy" '"xff": "127.0.0.1"' "$answer"
check "apps: bodies over 1 KB are refused" "413" \
  "$(head -c 4000 /dev/zero | tr '\0' 'x' | get sanathupadhya.com /api/apps/poker/stop -X POST --data-binary @- -o /dev/null -w '%{http_code}')"
check "apps: page protections on its answers" "x-content-type-options: nosniff" \
  "$(get sanathupadhya.com /api/apps/state -D - -o /dev/null | tr '[:upper:]' '[:lower:]')"

# Rate limits (_rate-limits.caddy). Every request here comes from 127.0.0.1, one visitor, so each
# check runs a zone up to its limit and looks at the answer after it. Last, because a used-up zone
# stays used up for its window.
many() { # n host path [curl options]: the status code of n requests over one connection
  local n=$1 host=$2 path=$3
  shift 3
  local urls=()
  for _ in $(seq 1 "$n"); do urls+=(-o /dev/null "https://$host:18443$path"); done
  curl -sk --noproxy "*" --max-time 60 --resolve "$host:18443:127.0.0.1" "$@" \
    -w '%{http_code}\n' "${urls[@]}" 2>&1 || true
}
codes=$(many 6 poker.sanathupadhya.com /api/auth/register -X POST)
if grep -q 429 <<< "$codes"; then
  echo "FAIL  limits: a sign-up code request under the limit got 429"
  fail=1
else
  echo "ok    limits: 6 sign-up code requests get through"
fi
over=$(get poker.sanathupadhya.com /api/auth/register -X POST -D - | tr '[:upper:]' '[:lower:]')
check "limits: the 7th code request in 10 minutes is refused" "http/2 429" "$over"
check "limits: with Retry-After" "retry-after: " "$over"
check "limits: the API's answer is JSON" "content-type: application/problem+json" "$over"
check "limits: the answer says what to do" '"status":429' "$over"
check "limits: HSTS on the answer too" "strict-transport-security: max-age=31536000" "$over"
# (The stand-in has no /api/auth/login, so reaching it means a 404.)
check "limits: code mails don't hold up other API requests" "404" \
  "$(get poker.sanathupadhya.com /api/auth/login -o /dev/null -w '%{http_code}')"
check "limits: nor the app's pages" "stand-in poker" "$(get poker.sanathupadhya.com /)"

# The checks above already sent Hold'em a few page requests, so 220 more go over 200: the first
# ones get through, and once one is refused, the rest of the 5 seconds are too.
codes=$(many 220 poker.sanathupadhya.com /)
first=$(grep -m1 -n -v '^200$' <<< "$codes" | cut -d: -f1)
if [ -z "$first" ] || [ "$first" -lt 190 ] || grep -q '^200$' <<< "$(tail -n +"$first" <<< "$codes")" \
  || grep -qv '^\(200\|429\)$' <<< "$codes"; then
  echo "FAIL  limits: 220 Hold'em page requests in 5 s got: $(sort <<< "$codes" | uniq -c | tr '\n' ' ')"
  fail=1
else
  echo "ok    limits: Hold'em page requests get through up to 200 in 5 s, then 429"
fi
over=$(get poker.sanathupadhya.com / -D - | tr '[:upper:]' '[:lower:]')
check "limits: and the next one too" "http/2 429" "$over"
check "limits: pages get a line of text" "too many requests from your network" "$over"
check "limits: not cached" "cache-control: no-store" "$over"
check "limits: one app's limit leaves the other alone" "stand-in churn" \
  "$(get churn.sanathupadhya.com /)"
check "limits: and the personal site" "personal site" "$(get sanathupadhya.com /)"

status=$(many 40 sanathupadhya.com /status/poker)
check "limits: status checks over 30 a minute are refused" "429" "$status"
check "limits: but the first of them got through" "200" "$(head -1 <<< "$status")"

contact=$(many 15 sanathupadhya.com /api/contact -X POST -H "Accept: application/json" --data "name=a")
check "limits: contact posts over 10 a minute are refused" "429" "$contact"
check "limits: the form's script gets its usual slow-down note" '{"status":"slow-down"}' \
  "$(post -H "Accept: application/json" --data "name=a")"
check "limits: a browser without the script goes to the not-sent page" \
  "location: /contact/not-sent/" "$(post --data "name=a" -D - -o /dev/null | tr '[:upper:]' '[:lower:]')"

apps=$(many 40 sanathupadhya.com /api/apps/state)
check "limits: App controls over 30 a minute are refused" "429" "$apps"
check "limits: but the first of them got through" "200" "$(head -1 <<< "$apps")"

if [ "$fail" != 0 ]; then
  echo "Caddy's log:"
  docker logs "$name" 2>&1 | tail -30
  exit 1
fi
echo "All sites answer."
