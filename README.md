# server-edge

Caddy (HTTPS) on ports 80 and 443, in front of every site on the VPS:

| Name | Goes to | Site file |
|---|---|---|
| `poker.sanathupadhya.com` | Texas Hold'em Poker, `127.0.0.1:3000` (repo `texas-hold-em-poker`, `/opt/holdem`) | `caddy/sites/poker.caddy` |
| `churn.sanathupadhya.com` | Churn of Ages, `127.0.0.1:3200` (repo `churn-of-ages`, `/opt/churn`) | `caddy/sites/churn.caddy` |
| `sanathupadhya.com` (and `www.` redirects there) | static files in `/opt/personal-website/public` (repo `personal-website`) | `caddy/sites/personal-site.caddy` |

Caddy used to live in the Hold'em repo, so every change to it waited for a Hold'em release. Here it
has its own repo, and a change goes live with a `git pull` and a reload, which keeps open
connections.

## Layout

| Path | What |
|---|---|
| `docker-compose.yml` | The `caddy` service: host network, 128 MB, certificates in the `holdem_caddy-data` volume |
| `caddy/Caddyfile` | Global settings (admin API on a socket only) and `import` of every site file |
| `caddy/sites/*.caddy` | One file per site |
| `scripts/deploy.sh` | On the server: pull, check, start or reload |
| `scripts/smoke-test.sh` | CI: runs Caddy with these site files in front of stand-ins and checks every name |

Caddy runs on the host's network, so it sees visitors' real addresses (also over IPv6) and ufw
decides who reaches ports 80 and 443. The apps publish their ports on `127.0.0.1` only, so Caddy
reaches them there, and no shared Docker network is needed.

The certificates and the ACME account stay in the Docker volume `holdem_caddy-data`, made by the
Hold'em app's Compose project before Caddy moved here. It's declared `external`, so nothing here
deletes it. Never delete it: Let's Encrypt allows only 5 certificates per name per week.

## Changing a site, or adding one

1. Edit or add a file in `caddy/sites/` on a branch and open a pull request. CI checks that Caddy
   loads the config, that it's formatted (`caddy fmt`), and that every name answers as expected.
2. Merge it.
3. On the server, as root:

   ```bash
   cd /opt/server-edge && ./scripts/deploy.sh
   ```

   It pulls `main`, checks the config in a one-off container (a config Caddy can't load stops here
   and the running Caddy keeps the old one), starts Caddy if it isn't running, and reloads it.

A new name also needs a DNS record pointing straight at the server (Cloudflare **DNS only**, grey
cloud) before Caddy can get its certificate; until then Caddy keeps retrying and the other sites
are unaffected. A new app publishes its port on `127.0.0.1` only (never `0.0.0.0`: Docker's
published ports skip ufw), and its site file forwards there.

Publishing a change to the personal site itself needs no reload: `git pull` in
`/opt/personal-website` is enough.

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
curl -sI https://sanathupadhya.com              # 200
curl -sI https://www.sanathupadhya.com          # 308 to https://sanathupadhya.com/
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
