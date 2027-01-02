#!/bin/bash
# Uptime history for the status page (sanathupadhya.com/status/, in the personal-website repo).
# Runs on the server every hour (systemd timer server-edge-uptime.timer, systemd/), as root from
# this checkout (/opt/server-edge). See the README, "Uptime history".
#
# Where the numbers come from: the Hold'em app's Alloy checks both apps' public addresses every
# 30 seconds from the server itself (blackbox probes "site", which is Hold'em, "churn", "cricket"
# and "mind"; the last two need PROBE_CRICKET_URL and PROBE_MIND_URL in /etc/holdem/holdem.env) and
# keeps the answers in its VictoriaMetrics (container victoriametrics, port 8428, not published). That keeps only 30 days, so each run
# reads the last 28 days from it, counts per app and per day (UTC) how many checks ran and how many
# passed, and keeps those counts here, for 90 days. Nothing about visitors is read or kept.
#
#   $STATE/days.tsv             app, day, checks passed, checks run; one line per app and day
#   $STATE/public/uptime.json   the same for the page, served by Caddy as /status/uptime.json
#                               (caddy/sites/personal-site.caddy; docker-compose.yml mounts
#                               $STATE/public there)
#
# Times an app was switched off on purpose with App controls (app-switch, see the README) aren't
# counted at all, neither as passed nor as run: app-switch keeps them in
# /var/lib/app-switch/off-periods.tsv (app, from, to in Unix seconds; to is empty while still off).
#
# A day already kept is replaced only by a count with at least as many checks, so a day that
# VictoriaMetrics lost (a reset, a restart that wiped it) keeps what was counted before. If
# VictoriaMetrics can't be reached, nothing is changed and the run fails (journalctl -u
# server-edge-uptime); the page keeps showing the last good file.
#
#   systemctl start server-edge-uptime    count now instead of at the next hour
#
# Settings read from the environment (all optional, for tests): UPTIME_VM_URL (default: the
# address of the Hold'em app's victoriametrics container, from Docker; UPTIME_VM_PROJECT names
# its Compose project, default monitoring then holdem, and UPTIME_VM_PORT its port, default 8428), UPTIME_STATE (default /var/lib/server-edge-uptime), UPTIME_NOW (the time
# to count up to, in Unix seconds; default now), UPTIME_SWITCH_PERIODS (default
# /var/lib/app-switch/off-periods.tsv; a missing file means nothing was switched off).
set -euo pipefail

STATE=${UPTIME_STATE:-/var/lib/server-edge-uptime}
PERIODS=${UPTIME_SWITCH_PERIODS:-/var/lib/app-switch/off-periods.tsv}
[ -r "$PERIODS" ] || PERIODS=/dev/null
NOW=${UPTIME_NOW:-$(date -u +%s)}
KEEP=90   # days shown on the page, today included
READ=28   # days read again from VictoriaMetrics each run (it keeps 30)

today=$((NOW / 86400))
from=$((today - READ))

mkdir -p "$STATE/public"
exec 9>> "$STATE/.lock"
flock -n 9 || { echo "Another run is still counting; skipping this one." >&2; exit 0; }

export_csv=$(mktemp "$STATE/.export.XXXXXX")
trap 'rm -f "$export_csv" "$STATE/.days.tsv.new" "$STATE/.uptime.json.new"' EXIT

# Where VictoriaMetrics answers. In production the Hold'em app publishes no port for it
# (docker-compose.prod.yml), so ask Docker for its container's address on the Hold'em network;
# the host reaches that directly. UPTIME_VM_URL overrides this (local runs, tests).
vm_url() {
  if [ -n "${UPTIME_VM_URL:-}" ]; then
    echo "$UPTIME_VM_URL"
    return
  fi
  local id ip project
  # server-edge's own monitoring project, or the Hold'em app's while it still runs its own.
  for project in ${UPTIME_VM_PROJECT:-monitoring holdem}; do
    id=$(docker ps --quiet \
      --filter "label=com.docker.compose.project=$project" \
      --filter label=com.docker.compose.service=victoriametrics | head -1)
    [ -z "$id" ] || break
  done
  if [ -z "$id" ]; then
    echo "No VictoriaMetrics container is running (projects: ${UPTIME_VM_PROJECT:-monitoring holdem}); nothing changed." >&2
    return 1
  fi
  ip=$(docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$id" \
    | awk '{print $1}')
  if [ -z "$ip" ]; then
    echo "VictoriaMetrics' container ($id) has no network address; nothing changed." >&2
    return 1
  fi
  echo "http://$ip:${UPTIME_VM_PORT:-8428}"
}
VM=$(vm_url) || exit 1

# Every check of every app since midnight (UTC) READ days ago, as "probe,unix seconds,0 or 1".
if ! curl -fsS --noproxy '*' --max-time 120 "$VM/api/v1/export/csv" \
    --data-urlencode 'format=probe,__timestamp__:unix_s,__value__' \
    --data-urlencode 'match[]=probe_success{job="probe",probe=~"site|churn|cricket|mind"}' \
    --data-urlencode "start=$((from * 86400))" \
    --data-urlencode "end=$NOW" > "$export_csv"; then
  echo "Can't read the checks from VictoriaMetrics at $VM (is the Hold'em app's monitoring up?); nothing changed." >&2
  exit 1
fi

touch "$STATE/days.tsv"

# Count, then merge with what's kept. Plain awk (mawk on Debian has no date functions), so days are
# numbers (Unix seconds / 86400) turned into dates with the usual civil-calendar sums.
awk -v from="$from" -v today="$today" -v keep="$KEEP" -v now="$NOW" -v periods="$PERIODS" '
  function ymd(d,   z, era, doe, yoe, y, doy, mp, dd, m) {
    z = d + 719468; era = int(z / 146097); doe = z - era * 146097
    yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
    y = yoe + era * 400; doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
    mp = int((5 * doy + 2) / 153); dd = doy - int((153 * mp + 2) / 5) + 1
    m = mp < 10 ? mp + 3 : mp - 9
    if (m <= 2) y++
    return sprintf("%04d-%02d-%02d", y, m, dd)
  }
  BEGIN {
    FS = "[\t,]"; oldest = ymd(today - keep + 1)
    # Switched off on purpose: app, from, to (empty while still off).
    while ((getline line < periods) > 0) {
      split(line, f, "\t")
      if (f[2] !~ /^[0-9]+$/) continue
      np++; pa[np] = f[1]; pf[np] = f[2] + 0; pt[np] = (f[3] ~ /^[0-9]+$/) ? f[3] + 0 : now + 0
    }
  }
  # What is kept already: app, day, passed, run.
  FILENAME == ARGV[1] {
    if (NF == 4) { old[$1 SUBSEP $2] = $3 SUBSEP $4 }
    next
  }
  # The checks. The same probe can come as more than one series (after a restart of Alloy), so a
  # moment counts once, and as passed if any of its answers passed.
  {
    gsub(/["\r]/, "")
    app = $1 == "site" ? "poker" : ($1 ~ /^(churn|cricket|mind)$/ ? $1 : "")
    if (app == "" || $3 !~ /^[0-9.]+$/ || $2 !~ /^[0-9.]+$/) next
    day = int($2 / 86400)
    if (day < from || day > today) next
    for (i = 1; i <= np; i++) if (pa[i] == app && $2 + 0 >= pf[i] && $2 + 0 < pt[i]) next
    key = app SUBSEP int($2)
    if (!(key in seen)) { seen[key] = 0; run[app SUBSEP day]++ }
    if ($3 + 0 >= 1 && seen[key] == 0) { seen[key] = 1; passed[app SUBSEP day]++ }
  }
  END {
    for (k in run) {
      split(k, p, SUBSEP); d = ymd(p[2]); nk = p[1] SUBSEP d
      if (nk in old) { split(old[nk], o, SUBSEP); if (o[2] + 0 > run[k]) continue }
      old[nk] = (passed[k] + 0) SUBSEP run[k]
    }
    for (k in old) {
      split(k, p, SUBSEP); split(old[k], o, SUBSEP)
      if (p[2] >= oldest && p[2] <= ymd(today)) printf "%s\t%s\t%d\t%d\n", p[1], p[2], o[1], o[2]
    }
  }
' "$STATE/days.tsv" "$export_csv" | LC_ALL=C sort > "$STATE/.days.tsv.new"

# The page's file. "last" is today on the server (UTC), so the page doesn't go by the visitor's
# clock; each day is [checks passed, checks run].
awk -v updated="$(date -u -d "@$NOW" +%Y-%m-%dT%H:%M:%SZ)" -v keep="$KEEP" '
  BEGIN { FS = "\t"; n["poker"] = 0; n["churn"] = 0; n["cricket"] = 0; n["mind"] = 0 }
  { line[$1] = line[$1] (n[$1]++ ? "," : "") sprintf("\"%s\":[%d,%d]", $2, $3, $4) }
  END {
    printf "{\"updated\":\"%s\",\"days\":%d,\"last\":\"%s\",\"apps\":{", updated, keep, substr(updated, 1, 10)
    printf "\"poker\":{%s},\"churn\":{%s},\"cricket\":{%s},\"mind\":{%s}}}\n", \
      line["poker"], line["churn"], line["cricket"], line["mind"]
  }
' "$STATE/.days.tsv.new" > "$STATE/.uptime.json.new"

chmod 644 "$STATE/.days.tsv.new" "$STATE/.uptime.json.new"
mv "$STATE/.days.tsv.new" "$STATE/days.tsv"
mv "$STATE/.uptime.json.new" "$STATE/public/uptime.json"
echo "Counted $(wc -l < "$export_csv") checks; $(wc -l < "$STATE/days.tsv") app-days kept."
