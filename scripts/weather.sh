#!/bin/bash
# New York's weather for the skyline on the personal site's home page (public/index.html in the
# personal-website repo). Runs on the server every 15 minutes (systemd timer
# server-edge-weather.timer, systemd/). See the README, "Weather".
#
# It asks the US National Weather Service (api.weather.gov, free, no key) for the latest reading at
# Central Park, and at the airports if that one is missing or old, and boils its short description
# ("Light Rain and Fog/Mist") down to what the skyline can draw:
#
#   $STATE/public/weather.json   served by Caddy as sanathupadhya.com/weather.json
#     sky       clear, some or cloudy
#     fall      none, rain, snow or mix
#     strength  1 light, 2 normal, 3 heavy; 0 when nothing falls
#     fog, storm, updated (when the reading was taken)
#
# Visitors' browsers only ever ask this site; the weather service sees one server asking four times
# an hour. If no station has a usable reading, nothing is changed and the run fails (journalctl -u
# server-edge-weather); the page ignores a reading older than three hours and shows a clear sky.
#
#   systemctl start server-edge-weather    fetch now instead of at the next quarter hour
#
# Settings read from the environment (all optional, for tests): WEATHER_URL (default
# https://api.weather.gov), WEATHER_STATIONS, WEATHER_STATE (default /var/lib/server-edge-weather),
# WEATHER_AGENT (the User-Agent the weather service asks for), WEATHER_NOW (Unix seconds).
set -euo pipefail

URL=${WEATHER_URL:-https://api.weather.gov}
STATIONS=${WEATHER_STATIONS:-KNYC KLGA KJFK KEWR}
STATE=${WEATHER_STATE:-/var/lib/server-edge-weather}
AGENT=${WEATHER_AGENT:-skyline-weather/1.0}
NOW=${WEATHER_NOW:-$(date -u +%s)}
MAX_AGE=$((2 * 3600))

mkdir -p "$STATE/public"
new=$STATE/.weather.json.new
trap 'rm -f "$new"' EXIT

# The first value of a text field in the answer. The two fields read here are plain text without
# quotes in them, so this needs no JSON tool on the server.
field() { # name
  tr '\n' ' ' | grep -oE "\"$1\" *: *\"[^\"]*\"" | head -1 | sed -E 's/^[^:]*: *"(.*)"$/\1/' || true
}

for station in $STATIONS; do
  if ! answer=$(curl -fsS --max-time 20 --max-filesize 200000 --retry 2 --retry-delay 6 \
    -A "$AGENT" -H 'Accept: application/geo+json' "$URL/stations/$station/observations/latest"); then
    echo "$station: no answer." >&2
    continue
  fi
  text=$(field textDescription <<< "$answer")
  taken=$(field timestamp <<< "$answer")
  if [ -z "$text" ] || ! at=$(date -u -d "$taken" +%s 2> /dev/null) || [ -z "$taken" ]; then
    echo "$station: the reading is empty." >&2
    continue
  fi
  if [ $((NOW - at)) -gt "$MAX_AGE" ] || [ $((at - NOW)) -gt 600 ]; then
    echo "$station: the reading is from $taken, not now." >&2
    continue
  fi

  words=${text,,}
  sky=clear fall=none strength=0 fog=false storm=false
  case $words in
    *mostly\ cloudy* | *overcast* | cloudy*) sky=cloudy ;;
    *cloud* | *mostly\ clear*) sky=some ;;
  esac
  case $words in
    *sleet* | *freezing\ rain* | *freezing\ drizzle* | *ice\ pellets* | *hail* | *rain*snow* | *snow*rain*) fall=mix ;;
    *snow* | *flurries* | *blizzard*) fall=snow ;;
    *rain* | *drizzle* | *showers* | *thunder* | *precipitation*) fall=rain ;;
  esac
  case $words in *thunder*) storm=true ;; esac
  case $words in *fog* | *mist* | *haze* | *smoke*) fog=true ;; esac
  if [ "$fall" != none ]; then
    sky=cloudy strength=2
    case $words in
      *heavy* | *blizzard*) strength=3 ;;
      *light* | *drizzle* | *flurries*) strength=1 ;;
    esac
  fi

  printf '{"updated":"%s","sky":"%s","fall":"%s","strength":%d,"fog":%s,"storm":%s}\n' \
    "$(date -u -d "@$at" +%Y-%m-%dT%H:%M:%SZ)" "$sky" "$fall" "$strength" "$fog" "$storm" > "$new"
  chmod 644 "$new"
  mv "$new" "$STATE/public/weather.json"
  echo "$station: $text ($taken)."
  exit 0
done

echo "No station has a usable reading; nothing changed." >&2
exit 1
