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
| `app-switch/` | App controls: the small service that switches the four apps on and off, its root helper `appctl`, its sudo rule and its tests ([App controls](#app-controls)) |
| `openbao/` | The shared OpenBao (secrets) for every app, its own Compose project `openbao` with its config; started by hand, never by a deploy ([OpenBao](#openbao)) |
| `scripts/openbao-unseal.sh` | On the server, every minute: unseals OpenBao if it's sealed |
| `scripts/openbao-snapshot.sh` | On the server, every night: a snapshot of OpenBao, 7 kept, optionally copied off the server |
| `scripts/openbao-test.sh`, `scripts/openbao-live-test.sh` | CI: check both scripts against a stand-in, then everything against a real, throwaway OpenBao |
| `monitoring/` | Logs, metrics and alerts for every app: Loki, VictoriaMetrics, Alloy and Grafana in their own Compose project `monitoring`; started by hand, never by a deploy ([Monitoring](#monitoring)) |
| `scripts/monitoring-env-from-holdem.sh` | Once, when moving: writes the monitoring settings file from the Hold'em app's settings |
| `scripts/monitoring-live-test.sh` | CI: runs `monitoring/` against a throwaway OpenBao and checks logs, metrics, alert rules and dashboards |
| `systemd/` | The timers and services that run `auto-deploy.sh`, `uptime-history.sh`, `weather.sh`, the OpenBao scripts and App controls |

Caddy forwards to six local ports: Hold'em on 3000, Churn of Ages on 3200, the personal site's contact form sender on 3300 (`sanathupadhya.com/api/contact`), the Cricket Predictor on 3400, Mind Palace on 3500, and App controls on 3600 (`sanathupadhya.com/api/apps`, [App controls](#app-controls)). The sender lives in the personal-website repo (`contact-sender/`, with its own setup steps) and runs as its own Compose project, so this repository only routes to it. If it isn't running, the form's script gets `{"status":"unavailable"}` and a browser without the script is sent to `/contact/not-sent/`.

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

- The Hold'em app's Alloy already checks the apps' public addresses every 30 seconds from the
  server (blackbox probes `site`, which is Hold'em, `churn`, `cricket` and `mind`; Cricket
  Predictor and Mind Palace are probed only once `PROBE_CRICKET_URL` and `PROBE_MIND_URL` are set
  in `/etc/holdem/holdem.env` and Hold'em is redeployed) and keeps the answers in its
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

Times an app was switched off with [App controls](#app-controls) aren't counted at all, neither as
passed nor as run, so a planned stop doesn't show as downtime.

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

## App controls

`sanathupadhya.com/controls/` (in the personal-website repo) lets Sanath switch the four apps
(Hold'em, Churn of Ages, the Cricket Predictor and Mind Palace) on and off, to free memory on the
server. The website itself stays on. The page is plain files, so it talks to one small service
here, `app-switch/app-switch.py` (Python's standard library only, about 15 MB), which Caddy
forwards `sanathupadhya.com/api/apps` to.

**What switching does.** Off is `docker stop` on the app's own web and server containers; on is
`docker start` on the same containers. Nothing is removed, rebuilt or updated, and the
databases, backups and Hold'em's monitoring keep running, so no data is lost and no backup fails.

| App | Stopped (Compose project: services) | Health check after a start |
|---|---|---|
| Hold'em | `holdem`: `frontend`, `backend-2`, `backend` | `127.0.0.1:3000/health` |
| Churn of Ages | `churn`: `web`, `server` | `127.0.0.1:3200/health` |
| Cricket Predictor | `cricket`: `cricket` | `127.0.0.1:3400/api/healthz` |
| Mind Palace | `mind-palace`: `web`, `backend` | `127.0.0.1:3500/health` |

The containers have `restart: unless-stopped`, so a switched-off app stays off after a reboot. The
Cricket Predictor's and Mind Palace's own deploy timers, which run every 5 minutes, skip an app
listed in `/var/lib/app-switch/off.json` (their repos' `deploy/auto-deploy.sh`), so they don't
start it again; once it's switched back on, their next run deploys any newer release. A deploy
you run yourself (Hold'em's or Churn of Ages' `deploy.sh`, or `up -d` by hand) starts the app;
App controls then sees it running and shows it as on.

**Safety.**

- `app-switch` runs as its own plain user, `app-switch`, with no Docker access. The one thing it
  can run as root is `app-switch/appctl`, through sudo, and `app-switch/sudoers` allows exactly
  nine command lines: `appctl status`, and `appctl start|stop` for each of the four apps. Any
  other app, action or extra word is refused by sudo before `appctl` runs.
- `appctl` must stay owned by root and writable only by root (it is, in this checkout).
- Every start and stop needs the owner's token in `Authorization: Bearer ...`. The server keeps
  only its SHA-256, in `/etc/app-switch/token.sha256` (root:app-switch, 0640), compared in
  constant time, as Mind Palace does. Five wrong tokens from one address within 15 minutes and
  that address is refused for 15 minutes; Caddy also allows each visitor 30 requests a minute
  here. It listens on `127.0.0.1:3600` only.
- One switch at a time per app. Every switch is logged (`journalctl -u app-switch` and
  `/var/lib/app-switch/log.tsv`) and the page shows the latest ones.
- `GET /api/apps/state` is public and says only which apps are switched off, for the app cards
  and the status page. Memory use, the log and the buttons need the token.

**Switched off isn't down.** An app switched off here shows as Offline (amber) on the home page
and the status page, not Down. `scripts/uptime-history.sh` leaves those times out of the uptime
bars (`/var/lib/app-switch/off-periods.tsv`). And `app-switch` writes
`/var/lib/app-switch/metrics/app_switch.prom` (`app_switched_off{app="poker"} 1` while it's
off), which the Hold'em app's Alloy reads, so its "Site not answering", backend and "Churn of Ages
not answering" alerts stay quiet for an app that's off on purpose (that part is in the Hold'em
repo, and goes live with its next release). A crash still shows as Down and still alerts.

```bash
systemctl status app-switch                   # running?
journalctl -u app-switch -n 50                # every switch, and anything that failed
cat /var/lib/app-switch/off.json              # what's switched off now
sudo -u app-switch sudo -n /opt/server-edge/app-switch/appctl status   # what it sees
```

**Setting it up, once,** as root on the server, after the pull request that adds it is merged and
Deploy on merge has pulled it (`journalctl -u server-edge-deploy -n 5`):

1. Python 3 (`python3 --version`; if it's missing, `apt install python3`), the user, and the sudo
   rule (`visudo` checks it before it's used):

   ```bash
   useradd --system --no-create-home --shell /usr/sbin/nologin app-switch
   cd /opt/server-edge
   visudo -cf app-switch/sudoers && install -m 0440 -o root -g root app-switch/sudoers /etc/sudoers.d/app-switch
   stat -c '%U %a' app-switch/appctl             # should say: root 755
   ```

2. The token. This makes a new one, prints it once and keeps only its SHA-256. Save it in your
   password manager; it's what you type on the App controls page:

   ```bash
   mkdir -p /etc/app-switch
   token=$(openssl rand -base64 32); echo "Your App controls token: $token"
   printf %s "$token" | sha256sum | cut -d' ' -f1 > /etc/app-switch/token.sha256; unset token
   chown root:app-switch /etc/app-switch/token.sha256 && chmod 640 /etc/app-switch/token.sha256
   ```

   To change it later, run the same lines again; it takes effect at once.

3. Start it and check:

   ```bash
   cp systemd/app-switch.service /etc/systemd/system/
   systemctl daemon-reload && systemctl enable --now app-switch
   curl -s http://127.0.0.1:3600/api/apps/state     # {"apps": {"poker": "on", ...}}
   ```

After a later change to `app-switch.py`, Deploy on merge pulls it but doesn't restart the
service: run `systemctl restart app-switch`. After a change to `app-switch/sudoers` or
`systemd/app-switch.service`, install it again as above. To turn it off:
`systemctl disable --now app-switch` (the page then says it can't reach the switch, and the
cards go back to the plain checks).

To test it without a server: `python3 app-switch/test-app-switch.py` and
`./app-switch/appctl-test.sh` (CI runs both).

## OpenBao

One OpenBao keeps the secrets of every app on this server: Hold'em's (database password, signing
key, Grafana, alerting), and the other apps' as they move in. Each app logs in with its own
AppRole, whose policy lets it read only `secret/<app>`. It's the OpenBao the Hold'em app set up,
moved here unchanged: the same data volume (`holdem_openbao-data`), the same secrets, policies and
logins, so nothing is set up again.

- `openbao/docker-compose.yml`, Compose project `openbao`, image `openbao/openbao:2.7.3`. Its config
  (`openbao/config/openbao.hcl`) keeps the Raft path and node name the data was written with.
- Apps reach it as `http://openbao:8200` on the Docker network `openbao`, created once by hand so
  no project owns it. For an SSH tunnel it's also on `127.0.0.1:8200`, never on a public address.
- **Nothing here starts it by itself.** `scripts/deploy.sh` (Deploy on merge) only touches Caddy,
  so merging a change under `openbao/` changes nothing that runs. After a config or image change,
  restart it by hand (below); it comes back sealed, and the timer unseals it.
- It starts sealed after every start. `openbao-unseal.timer` runs `scripts/openbao-unseal.sh` at
  boot and every minute, which unseals it with `/etc/server-edge/openbao/unseal-key` (root only,
  mode 600) through the API. Until then no app that restarts can read its secrets.
- `openbao-snapshot.timer` runs `scripts/openbao-snapshot.sh` at 03:40 every night: it logs in with
  the `openbao-backup` AppRole (it may only take snapshots; its login is in
  `/etc/server-edge/openbao`), saves a Raft snapshot in `/var/lib/server-edge-openbao/snapshots`
  and keeps 7. A snapshot is encrypted by OpenBao and useless without the unseal key. To copy each
  one off the server too, put `OPENBAO_BACKUP_REMOTE=storagebox:openbao` (any rclone remote in
  `/etc/holdem/rclone.conf`) in `/etc/server-edge/openbao/backup.env`, and
  `OPENBAO_BACKUP_PING_URL=...` for a dead man's switch. Old copies there aren't pruned.

Always name the project (`-p openbao`): a shell that ran `holdem` has `COMPOSE_PROJECT_NAME=holdem`
set, and without `-p` Compose would start this OpenBao as part of the Hold'em project.

```bash
cd /opt/server-edge
docker compose -p openbao -f openbao/docker-compose.yml ps             # running?
docker compose -p openbao -f openbao/docker-compose.yml logs --tail 50
docker compose -p openbao -f openbao/docker-compose.yml up -d          # after a config or image change
curl -s http://127.0.0.1:8200/v1/sys/seal-status                       # "sealed":false
journalctl -u openbao-unseal -n 20                                     # quiet unless it unsealed
systemctl start openbao-snapshot && journalctl -u openbao-snapshot -n 5
```

Never delete the `holdem_openbao-data` volume, never run `down -v` without `-p openbao` and the
file, and never run this OpenBao and the Hold'em app's at the same time: they'd share one volume.

**Moving it here, once.** The Hold'em app's docs (`docs/operations.md`, "OpenBao in server-edge")
have the same steps from its side. Before starting: this change is merged and pulled (Deploy on
merge does that; it starts nothing for OpenBao), the Hold'em change is in a release that isn't
deployed yet, and the root session (the OpenBao runbook) is done, so `/etc/server-edge/openbao`
holds the `openbao-backup` login. As root on the server:

1. The network, and the unseal key where the timer reads it:

   ```bash
   docker network create openbao
   install -d -m 700 /etc/server-edge/openbao
   install -m 600 /etc/holdem/openbao/unseal-key /etc/server-edge/openbao/unseal-key
   ```

2. Stop the Hold'em app's OpenBao. Its backends keep running on what they've loaded; one that
   restarts before step 5 can't start.

   ```bash
   cd /opt/holdem && docker compose -f docker-compose.yml -f docker-compose.prod.yml stop openbao
   docker compose -f docker-compose.yml -f docker-compose.prod.yml rm -f openbao
   ```

3. Start it here, with the timers:

   ```bash
   cd /opt/server-edge && unset COMPOSE_FILE COMPOSE_PROJECT_NAME
   docker compose -p openbao -f openbao/docker-compose.yml up -d
   cp systemd/openbao-unseal.* systemd/openbao-snapshot.* /etc/systemd/system/
   systemctl daemon-reload
   systemctl enable --now openbao-unseal.timer openbao-snapshot.timer
   systemctl start openbao-unseal && curl -s http://127.0.0.1:8200/v1/sys/seal-status
   ```

   The last line should show `"initialized":true` and `"sealed":false`.

4. Point the Hold'em app at it: add this line to `/etc/holdem/holdem.env`, and make the `holdem`
   shortcut in `/root/.bashrc` read it (`export COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.yml:docker-compose.prod.yml}"`).

   ```bash
   COMPOSE_FILE=docker-compose.yml:docker-compose.prod.yml:docker-compose.openbao-external.yml
   ```

5. Deploy the Hold'em release with that change (`./scripts/deploy.sh vX.Y.Z`, or Admin › Deploy).
   Then check a sign-in works, `systemctl start openbao-snapshot` saves a snapshot, and Grafana's
   OpenBao probe is green.

To go back: `docker compose -p openbao -f openbao/docker-compose.yml down` (never `-v`),
`systemctl disable --now openbao-unseal.timer openbao-snapshot.timer`, remove the `COMPOSE_FILE`
line from `holdem.env` and deploy Hold'em again: its own OpenBao starts on the same data.

To restore a snapshot (the data volume was lost or damaged): start an empty OpenBao here on a new
volume, initialise it with one key share, then
`curl -X POST -H "X-Vault-Token: <its root token>" --data-binary @<snapshot> http://127.0.0.1:8200/v1/sys/storage/raft/snapshot-force`.
OpenBao then holds the old data and is sealed: unseal it with the old unseal key, and revoke the
new root token.

To test the scripts without a server: `./scripts/openbao-test.sh` (a stand-in), or
`./scripts/openbao-live-test.sh` (needs Docker; a throwaway OpenBao). CI runs both.

## Monitoring

Logs, metrics and alerts for every app on the server, in their own Compose project `monitoring`
(`monitoring/docker-compose.yml`). They used to run inside the Hold'em app; they run here on the
same four data volumes (`holdem_loki-data`, `holdem_metrics-data`, `holdem_grafana-data`,
`holdem_alloy-data`), so the history, Grafana's users and its alert state carry over.

- **Alloy** (`monitoring/alloy/config.alloy`) ships the output of every container that Compose
  started, from every project, to **Loki** (14 days), labelled `project`, `service`, `container`
  and `stream`. It scrapes the host, every container (with `project` and `service` labels), the
  Hold'em backends, Postgres and Valkey, OpenBao and the sites' public addresses into
  **VictoriaMetrics** (30 days). It reaches the Hold'em services on the Docker network
  `monitoring`, where that app's `docker-compose.monitoring-external.yml` names them
  `holdem-backend`, `holdem-backend-2`, `holdem-valkey` and `holdem-postgres-exporter`, and OpenBao
  on the network `openbao`. Before, only Hold'em, Churn of Ages and Caddy were shipped to Loki; now
  Mind Palace, the Cricket Predictor and the contact form are too.
- **Grafana** (`monitoring/grafana/`) on `127.0.0.1:3001` for an SSH tunnel, with the same
  dashboards and alert rules as before. The container alerts now say which project a service
  belongs to, and "Backup failed" and "Many error logs" look at Hold'em only, since other apps'
  lines now arrive too.
- **Secrets** come from OpenBao: the one-off `secrets-init` and `secrets-init-alerting` containers
  log in with the `monitoring-init` AppRole (login in `/etc/server-edge/openbao`, made by the
  OpenBao root session) and copy Grafana's admin password (`secret/grafana`), the SMTP key and the
  Telegram bot token (`secret/alerting`) into the volume `grafana-secrets`, on every `up`.
- **Settings** (no secrets) are in `/etc/server-edge/monitoring.env`; the top of
  `monitoring/docker-compose.yml` lists them.
- **Nothing here starts it by itself**: `scripts/deploy.sh` only touches Caddy. After a change to
  `monitoring/` is merged and pulled, restart it by hand (below).
- The status page's uptime history (`scripts/uptime-history.sh`) reads this VictoriaMetrics, or
  the Hold'em app's while that one still runs.

Always name the project (`-p monitoring`), as for OpenBao:

```bash
cd /opt/server-edge
docker compose -p monitoring -f monitoring/docker-compose.yml ps -a            # secrets-init: Exited (0)
docker compose -p monitoring -f monitoring/docker-compose.yml up -d            # after a change here
docker compose -p monitoring -f monitoring/docker-compose.yml logs --tail 30 grafana
```

Never run `down -v` without `-p monitoring` and the file, and never run this stack and the Hold'em
app's own monitoring at the same time: they'd share the data volumes and port 3001.

**Moving it here, once.** Before starting: this change is merged and pulled (Deploy on merge
does that; it starts nothing), the Hold'em change (`docker-compose.monitoring-external.yml`) is in
a release that isn't deployed yet, and OpenBao already runs here. As root on the server, in tmux:

1. The network, and the settings file made from the Hold'em app's settings (it prints the file;
   check `ALERT_EMAIL` and `GF_SMTP_HOST`):

   ```bash
   docker network create monitoring
   ```
   ```bash
   /opt/server-edge/scripts/monitoring-env-from-holdem.sh
   ```

2. Point the Hold'em app at it. This adds the new file to the end of its `COMPOSE_FILE` line:

   ```bash
   sed -i '/^COMPOSE_FILE=/ s/$/:docker-compose.monitoring-external.yml/' /etc/holdem/holdem.env && grep '^COMPOSE_FILE=' /etc/holdem/holdem.env
   ```

3. Deploy that Hold'em release (`cd /opt/holdem && ./scripts/deploy.sh vX.Y.Z`). Its backends,
   Valkey and Postgres exporter join the `monitoring` network; its own monitoring keeps running
   for now.
4. Stop the Hold'em app's own monitoring:

   ```bash
   cd /opt/holdem && docker compose --profile local-monitoring stop grafana alloy loki victoriametrics
   ```
   ```bash
   docker compose --profile local-monitoring rm -f grafana alloy loki victoriametrics
   ```

5. Start it here:

   ```bash
   cd /opt/server-edge && unset COMPOSE_FILE COMPOSE_PROJECT_NAME
   ```
   ```bash
   docker compose -p monitoring -f monitoring/docker-compose.yml up -d
   ```

6. Check it: `docker compose -p monitoring -f monitoring/docker-compose.yml ps -a` shows
   `secrets-init` and `secrets-init-alerting` as `Exited (0)` and the rest up (Grafana `healthy`
   after about a minute). In Grafana (SSH tunnel to port 3001, same admin password), the Hold'em
   overview fills in again within a couple of minutes, with no gap in the older data. Then
   `systemctl start server-edge-uptime && journalctl -u server-edge-uptime -n 3` counts from here.

To go back: `docker compose -p monitoring -f monitoring/docker-compose.yml down` (never `-v`),
remove `:docker-compose.monitoring-external.yml` from `COMPOSE_FILE` in `/etc/holdem/holdem.env`,
and deploy Hold'em again: its own monitoring starts on the same data.

To test it without a server: `./scripts/monitoring-live-test.sh` (needs Docker; CI runs it).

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
curl -s https://sanathupadhya.com/status/cricket  # the same for the Cricket Predictor
curl -s https://sanathupadhya.com/status/mind   # the same for Mind Palace
curl -s https://sanathupadhya.com/api/apps/state  # which apps are switched off (App controls)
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
