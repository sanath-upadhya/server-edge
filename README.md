# server-edge

Caddy (HTTPS) on ports 80 and 443, in front of every site on the VPS:

| Name | Goes to | Site file |
|---|---|---|
| `poker.sanathupadhya.com` | Texas Hold'em Poker, `127.0.0.1:3000` (repo `texas-hold-em-poker`, `/opt/holdem`) | `caddy/sites/poker.caddy` |
| `churn.sanathupadhya.com` | Churn of Ages, `127.0.0.1:3200` (repo `churn-of-ages`, `/opt/churn`) | `caddy/sites/churn.caddy` |
| `cricket.sanathupadhya.com` | Cricket Predictor, `127.0.0.1:3400` (repo `cricket-predictor`, `/opt/cricket`) | `caddy/sites/cricket.caddy` |
| `mind.sanathupadhya.com` | Mind Palace, `127.0.0.1:3500` (repo `mind-palace`, `/opt/mind-palace`) | `caddy/sites/mind.caddy` |
| `sanathupadhya.com` (and `www.` redirects there) | static files in `/opt/personal-website/public` (repo `personal-website`) | `caddy/sites/personal-site.caddy` |

Caddy used to live in the Hold'em repo, so every change to it waited for a Hold'em release. Here it
has its own repo, and a change goes live with a `git pull` and a reload, which keeps open
connections.

## Layout

| Path | What |
|---|---|
| `docker-compose.yml` | The `caddy` service: host network, 256 MB, certificates in the `holdem_caddy-data` volume |
| `image/Dockerfile` | Caddy with the rate limit plugin, built on the server ([Rate limits](#rate-limits)) |
| `caddy/Caddyfile` | Global settings (admin API on a socket only) and `import` of every site file |
| `caddy/sites/*.caddy` | One file per site, plus `_app-security-headers.caddy` (the browser protections the two apps share) and `_rate-limits.caddy` (per-visitor limits) |
| `scripts/deploy.sh` | On the server: pull, check, start or reload |
| `scripts/smoke-test.sh` | CI: runs Caddy with these site files in front of stand-ins and checks every name |
| `scripts/auto-deploy.sh` | On the server, every minute: deploys new merges to main of the personal site and of this repository ([Deploy on merge](#deploy-on-merge)) |
| `scripts/auto-deploy-test.sh` | CI: checks `auto-deploy.sh` against local stand-ins for GitHub and the server |
| `scripts/uptime-history.sh` | On the server, every hour: 90 days of daily uptime for the status page ([Uptime history](#uptime-history)) |
| `scripts/uptime-history-test.sh` | CI: checks `uptime-history.sh` against a stand-in for VictoriaMetrics |
| `scripts/weather.sh` | On the server, every 15 minutes: New York's weather for the skyline on the personal site ([Weather](#weather)) |
| `scripts/weather-test.sh` | CI: checks `weather.sh` against a stand-in for the weather service |
| `systemd/` | The timers and services that run `auto-deploy.sh`, `uptime-history.sh` and `weather.sh` |

Caddy forwards to five local ports: Hold'em on 3000, Churn of Ages on 3200, the personal site's contact form sender on 3300 (`sanathupadhya.com/api/contact`), the Cricket Predictor on 3400, and Mind Palace on 3500. The sender lives in the personal-website repo (`contact-sender/`, with its own setup steps) and runs as its own Compose project, so this repository only routes to it. If it isn't running, the form's script gets `{"status":"unavailable"}` and a browser without the script is sent to `/contact/not-sent/`.

Caddy runs on the host's network, so it sees visitors' real addresses (also over IPv6) and ufw
decides who reaches ports 80 and 443. The apps publish their ports on `127.0.0.1` only, so Caddy
reaches them there, and no shared Docker network is needed.

The certificates and the ACME account stay in the Docker volume `holdem_caddy-data`, made by the
Hold'em app's Compose project before Caddy moved here. It's declared `external`, so nothing here
deletes it. Never delete it: Let's Encrypt allows only 5 certificates per name per week.

## Rate limits

Every site has per-visitor limits, so one address can't flood the server: a visitor over a limit
gets `429 Too Many Requests` with a `Retry-After` header, and the request never reaches the app.
The numbers, why each one is what it is, and how to change one are in
`caddy/sites/_rate-limits.caddy`. In short, per visitor:

| Where | Limit |
|---|---|
| Hold'em and Churn: sign-up and password-reset code emails | 6 per 10 minutes |
| Hold'em and Churn: `/api/*` and the game socket | 100 per 5 seconds |
| Churn's pages and files | 400 per 5 seconds |
| Hold'em's pages and files | 200 per 5 seconds |
| Cricket Predictor: simulations (`POST /api/simulate`) | 20 per minute |
| Cricket Predictor: the rest of `/api/*` | 100 per 5 seconds |
| Cricket Predictor's pages and files | 200 per 5 seconds |
| Mind Palace: `/api/*` | 100 per 5 seconds |
| Mind Palace's pages and files | 200 per 5 seconds |
| `sanathupadhya.com/api/contact` | 10 per minute |
| `sanathupadhya.com/status/*` | 30 per minute |
| The rest of `sanathupadhya.com` | 200 per 5 seconds |

Stock Caddy has no rate limiter, so `image/Dockerfile` builds Caddy with the
[caddy-ratelimit](https://github.com/mholt/caddy-ratelimit) plugin, on the server: Compose builds
it on every `up` or `run` (`pull_policy: build`), which takes a second from Docker's cache. After a
change to `image/Dockerfile` (or after the cache is cleared), the next deploy compiles it first: a
minute or two and about 500 MB of memory, then Caddy is recreated with the new image (a few seconds
without HTTPS). If the build fails, the deploy stops before Caddy is touched.

Who hits a limit, on the server: `docker compose logs caddy | grep "rate limit exceeded"`.

## Changing a site, or adding one

1. Edit or add a file in `caddy/sites/` on a branch and open a pull request. CI checks that Caddy
   loads the config, that it's formatted (`caddy fmt`), and that every name answers as expected.
2. Merge it. Within about a minute the server runs `scripts/deploy.sh` by itself
   ([Deploy on merge](#deploy-on-merge)).

   `deploy.sh` pulls `main`, checks the config in a one-off container (a config Caddy can't load
   stops here and the running Caddy keeps the old one), starts Caddy if it isn't running, and
   reloads it. To run it by hand instead, as root on the server:

   ```bash
   cd /opt/server-edge && ./scripts/deploy.sh
   ```

A new name also needs a DNS record pointing straight at the server (Cloudflare **DNS only**, grey
cloud) before Caddy can get its certificate; until then Caddy keeps retrying and the other sites
are unaffected. A new app publishes its port on `127.0.0.1` only (never `0.0.0.0`: Docker's
published ports skip ufw), and its site file forwards there.

Publishing a change to the personal site itself needs no reload: merging to its `main` is enough,
and the server pulls it within about a minute.

## Deploy on merge

A merge to `main` goes live by itself, within about a minute, in two repositories:

| Repository | What happens on the server |
|---|---|
| `personal-website` | `/opt/personal-website` is fast-forwarded to `main`; Caddy serves the new files at once |
| `server-edge` (this one) | `scripts/deploy.sh` runs: pull, check the config, reload Caddy |

The Hold'em app and Churn of Ages aren't part of this; they deploy their tagged releases as before.

**How.** A systemd timer on the server (`systemd/server-edge-deploy.timer`) runs
`scripts/auto-deploy.sh` as root a minute after boot and then a minute after each run ends. It
fetches `main` of both repositories and deploys what's new, the personal site first (so a Caddy
change that needs a new page finds it). It's the same pattern as the Hold'em app's
`holdem-deploy.timer`: the server only reads from GitHub, so GitHub holds no SSH key or other secret
for the server, no deploy user exists, and no port is opened. Whoever can merge to `main` can
publish, as before, and nobody else can.

**When a deploy fails.** A commit that doesn't deploy (Caddy can't load the config, local changes in
a checkout, a `main` that was force-pushed) is logged once and not tried again, and the site keeps
what it had. The next merge is tried as usual, so the fix is another pull request. Don't leave a
failed Caddy config for long: the checkout already holds it, and Caddy would read it on its next
restart (CI's checks on the pull request make this rare).

```bash
journalctl -u server-edge-deploy -n 50     # what it deployed, and any failure (look for "NOT deployed")
systemctl list-timers server-edge-deploy   # when it runs next
systemctl start server-edge-deploy         # deploy now instead of within the minute
touch /var/lib/server-edge-deploy/paused   # stop deploying merges; rm the file to go on
```

**Setting it up, once,** as root on the server, after the pull request that adds it is merged:

1. Check that both checkouts are on `main` with no local changes (each should say
   `On branch main` and `nothing to commit`):

   ```bash
   git -C /opt/personal-website status
   git -C /opt/server-edge status
   ```

2. Pull this repository by hand one last time, which brings the timer and the script:

   ```bash
   cd /opt/server-edge && ./scripts/deploy.sh
   ```

3. Install and start the timer, then run it once and look at what it did:

   ```bash
   cp systemd/server-edge-deploy.service systemd/server-edge-deploy.timer /etc/systemd/system/
   systemctl daemon-reload && systemctl enable --now server-edge-deploy.timer
   systemctl start server-edge-deploy && journalctl -u server-edge-deploy -n 20
   ```

   No output means nothing was waiting to deploy. The first run takes the commit that's checked
   out in `/opt/server-edge` as the one Caddy has loaded.

If a later change edits the files in `systemd/`, copy them again and run `systemctl daemon-reload`.
To turn it off: `systemctl disable --now server-edge-deploy.timer`.

To test the script without a server: `./scripts/auto-deploy-test.sh` (CI runs it too).

## Uptime history

The status page (`sanathupadhya.com/status/`, in the personal-website repo) shows a bar per day for
the last 90 days for each app. The numbers are the server's own checks, never visitor data:

- The Hold'em app's Alloy already checks both apps' public addresses every 30 seconds from the
  server (blackbox probes `site`, which is Hold'em, and `churn`) and keeps the answers in its
  VictoriaMetrics (its `victoriametrics` container, port 8428). That keeps only 30 days. In
  production that port isn't published on the host, so the job asks Docker for the container's
  address on the Hold'em network and reads it there.
- Every hour, `scripts/uptime-history.sh` (timer `server-edge-uptime.timer`) reads the last 28 days
  of those checks and counts, per app and per day (UTC), how many ran and how many passed. It keeps
  the counts in `/var/lib/server-edge-uptime/days.tsv`, for 90 days, so the history outlives
  VictoriaMetrics' 30. A day already counted is only replaced by a count with at least as many
  checks, so data VictoriaMetrics loses doesn't erase a day.
- It writes the same counts to `/var/lib/server-edge-uptime/public/uptime.json`, which Caddy serves
  as `sanathupadhya.com/status/uptime.json` (`docker-compose.yml` mounts that folder at
  `/srv/uptime`). It's a few KB.

If VictoriaMetrics can't be reached, the run fails and changes nothing; the page keeps the last
file. The first run fills in the days VictoriaMetrics still has (up to 28), so the bars start
with about four weeks of history and grow to 90 days. Days with no checks at all (before that, or
while the Hold'em app's monitoring was down) show as empty bars, never as down. Because the checks
run on the same server, a problem with the network between visitors and the server doesn't show.

```bash
systemctl start server-edge-uptime                 # count now instead of at the next hour
journalctl -u server-edge-uptime -n 20             # what it counted, or why it failed
cat /var/lib/server-edge-uptime/days.tsv           # app, day, checks passed, checks run
curl -s https://sanathupadhya.com/status/uptime.json
```

**Setting it up, once,** as root on the server, after the pull request that adds it is merged and
Deploy on merge has pulled it (`journalctl -u server-edge-deploy -n 5` shows the deploy; Caddy
is recreated once for the new folder, a few seconds without HTTPS):

```bash
cd /opt/server-edge
cp systemd/server-edge-uptime.service systemd/server-edge-uptime.timer /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now server-edge-uptime.timer
systemctl start server-edge-uptime && journalctl -u server-edge-uptime -n 5
```

The last line should end with something like "Counted 160000 checks; 40 app-days kept." To turn
it off: `systemctl disable --now server-edge-uptime.timer` (the page then keeps showing the last
file; delete `/var/lib/server-edge-uptime` to remove the history too).

To test the script without a server: `./scripts/uptime-history-test.sh` (CI runs it too).

## Weather

The skyline on the personal site's home page shows New York's real weather. Every 15 minutes
`scripts/weather.sh` (timer `server-edge-weather.timer`) asks the US National Weather Service
(`api.weather.gov`, free, no key) for the latest reading at Central Park, or at LaGuardia, JFK or
Newark if that one is missing or more than two hours old. It writes a one-line summary to
`/var/lib/server-edge-weather/public/weather.json`, which Caddy serves as
`sanathupadhya.com/weather.json` (`docker-compose.yml` mounts that folder at `/srv/weather`).
Visitors' browsers only ask this site, never the weather service.

If no station answers, the run fails and changes nothing. The page ignores a reading older than
three hours and shows a clear sky, so a long outage never leaves old rain on the page.

```bash
systemctl start server-edge-weather                # fetch now
journalctl -u server-edge-weather -n 5             # what it read, or why it failed
curl -s https://sanathupadhya.com/weather.json
```

**Setting it up, once,** as root on the server, after the pull request that adds it is merged and
Deploy on merge has pulled it (Caddy is recreated once for the new folder, a few seconds without
HTTPS):

```bash
cd /opt/server-edge
cp systemd/server-edge-weather.service systemd/server-edge-weather.timer /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now server-edge-weather.timer
systemctl start server-edge-weather && journalctl -u server-edge-weather -n 5
```

The last line should show something like "KNYC: Light Rain (2026-12-25T02:51:00+00:00)." To turn it
off: `systemctl disable --now server-edge-weather.timer` (the skyline goes back to a clear sky).

To test the script without a server: `./scripts/weather-test.sh` (CI runs it too).

## A shell that ran `holdem`

The Hold'em app's `holdem` shortcut sets `COMPOSE_FILE` to Hold'em's compose files, and that stays
set after `cd /opt/server-edge`, so a plain `docker compose ...` here then fails with "stat
/opt/server-edge/docker-compose.prod.yml: no such file or directory". `scripts/deploy.sh` ignores
it by itself. For commands by hand, run `unset COMPOSE_FILE COMPOSE_PROJECT_NAME` first (or use a
new shell).

## Checking it

From anywhere:

```bash
curl -sI https://poker.sanathupadhya.com        # 200, with strict-transport-security
curl -sI http://poker.sanathupadhya.com         # 308 to https://
curl -sI https://churn.sanathupadhya.com        # 200

curl -sI https://cricket.sanathupadhya.com      # 200
curl -sI https://mind.sanathupadhya.com         # 200
curl -sI https://sanathupadhya.com              # 200
curl -sI https://www.sanathupadhya.com          # 308 to https://sanathupadhya.com/
curl -s https://sanathupadhya.com/status/poker  # {"status":"up"}: the Live dot on the Hold'em card
curl -s https://sanathupadhya.com/status/churn  # {"status":"up"}: the same for Churn of Ages
curl -s https://sanathupadhya.com/status/uptime.json  # 90 days of daily uptime (Uptime history)
```

On the server: `cd /opt/server-edge && docker compose logs --tail 50 caddy` (certificates obtained or
renewed, errors). Its output also reaches Grafana with the Hold'em app's logs, as
`project="server-edge"`. The Hold'em app's probes still watch both public addresses and the
certificates' expiry, and alert as before.

## First-time setup

The move plan has the full cutover from the Hold'em app's Caddy, with a check and a way back. In
short, as root on the server:

1. This repository is private, so the server reads it with a read-only deploy key:

   ```bash
   ssh-keygen -t ed25519 -N "" -C "server-edge deploy key" -f /root/.ssh/server-edge
   cat /root/.ssh/server-edge.pub
   ```

   Add that line on GitHub under the repository's **Settings › Deploy keys › Add deploy key**
   (leave "Allow write access" off). Then tell SSH to use it for this repository:

   ```bash
   cat >> /root/.ssh/config <<'SSH'
   Host github-server-edge
     HostName github.com
     User git
     IdentityFile /root/.ssh/server-edge
     IdentitiesOnly yes
   SSH
   ```

2. Clone and check:

   ```bash
   git clone github-server-edge:sanath-upadhya/server-edge.git /opt/server-edge
   cd /opt/server-edge && docker compose config --quiet   # the volume and paths are right
   ```

3. Stop the Hold'em app's Caddy and run `./scripts/deploy.sh` (the plan's cutover).
