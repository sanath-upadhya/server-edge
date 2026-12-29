#!/usr/bin/env python3
"""app-switch: switches four apps on the server on and off, for the App controls page
(sanathupadhya.com/controls/, in the personal-website repo).

A small HTTP service, Python's standard library only, on 127.0.0.1:3600. Caddy forwards
sanathupadhya.com/api/apps and /api/apps/* to it (caddy/sites/personal-site.caddy). It runs as
its own plain user, app-switch, with no Docker access: the one thing it can run as root is
app-switch/appctl, through sudo, with the nine command lines app-switch/sudoers allows (status,
and start or stop of each app). See the README, "App controls".

    GET  /api/apps/state            public: {"apps":{"poker":"on","cricket":"off",...}}, where
                                    "off" means switched off here (or starting or stopping);
                                    the app cards and the status page show Offline for it
    GET  /api/apps                  owner: every app's state and memory, the server's memory,
                                    the latest switches
    POST /api/apps/<app>/start      owner: switch an app on (202; it starts in the background)
    POST /api/apps/<app>/stop       owner: switch an app off

"Owner" means the header `Authorization: Bearer <token>`. The server keeps only the token's
SHA-256 (APP_SWITCH_TOKEN_FILE, one line of hex), compared in constant time. Five wrong tokens
from one address within 15 minutes and that address is refused for 15 minutes. Caddy also
limits each visitor to 30 requests a minute here (caddy/sites/_rate-limits.caddy).

What it keeps, in APP_SWITCH_STATE (default /var/lib/app-switch):
    off.json                 the apps switched off here (from the moment a stop begins), and
                             since when; the Cricket Predictor's and Mind Palace's own deploy
                             timers skip an app listed here, so they don't start it again
    off-periods.tsv          app, from, to (Unix seconds; to is empty while still off), for
                             scripts/uptime-history.sh, which leaves those times out of the
                             status page's uptime bars
    log.tsv                  every switch: time, app, what, result
    metrics/app_switch.prom  app_switched_off{app="..."} 0 or 1, which the Hold'em app's Alloy
                             reads (its textfile collector), so its alerts stay quiet for an app
                             that's off on purpose
"""

import hashlib
import hmac
import http.server
import json
import os
import re
import subprocess
import sys
import threading
import time
import urllib.request

LISTEN = os.environ.get("APP_SWITCH_LISTEN", "127.0.0.1:3600")
STATE = os.environ.get("APP_SWITCH_STATE", "/var/lib/app-switch")
TOKEN_FILE = os.environ.get("APP_SWITCH_TOKEN_FILE", "/etc/app-switch/token.sha256")
APPCTL = os.environ.get("APP_SWITCH_APPCTL", "sudo -n /opt/server-edge/app-switch/appctl").split()
MEMINFO = os.environ.get("APP_SWITCH_MEMINFO", "/proc/meminfo")
HEALTH_WAIT = float(os.environ.get("APP_SWITCH_HEALTH_WAIT", "180"))  # seconds after a start
HEALTH_EVERY = float(os.environ.get("APP_SWITCH_HEALTH_EVERY", "3"))
REFRESH_EVERY = float(os.environ.get("APP_SWITCH_REFRESH_EVERY", "15"))
HEALTH_HOST = os.environ.get("APP_SWITCH_HEALTH_HOST", "127.0.0.1")  # tests use their own ports
PORT_SHIFT = int(os.environ.get("APP_SWITCH_PORT_SHIFT", "0"))

# id, name, public address, local port, health path: the same checks Caddy's /status/<app> asks.
APPS = [
    ("poker", "Texas Hold'em Poker", "poker.sanathupadhya.com", 3000, "/health"),
    ("churn", "Churn of Ages", "churn.sanathupadhya.com", 3200, "/health"),
    ("cricket", "Cricket Predictor", "cricket.sanathupadhya.com", 3400, "/api/healthz"),
    ("mind", "Mind Palace", "mind.sanathupadhya.com", 3500, "/health"),
]
IDS = [a[0] for a in APPS]
NAMES = {a[0]: a[1] for a in APPS}

TRIES = 5            # wrong tokens from one address ...
TRY_WINDOW = 15 * 60  # ... within this many seconds, and it's refused ...
LOCK_FOR = 15 * 60    # ... for this long
LOG_KEEP = 200        # lines of log.tsv
PERIOD_KEEP = 120 * 86400  # off periods older than this are dropped (the bars show 90 days)

lock = threading.RLock()
busy = {}            # app -> "starting" | "stopping"
problem = {}         # app -> the last switch's failure, shown on the page
status = {}          # app -> {"running", "total", "memory"} from appctl status
status_at = 0.0
failures = {}        # address -> [times of wrong tokens]
no_proxy = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def path(name):
    return os.path.join(STATE, name)


def write_atomic(name, text, mode=0o644):
    target = path(name)
    tmp = target + ".new"
    with open(tmp, "w") as f:
        f.write(text)
    os.chmod(tmp, mode)
    os.replace(tmp, target)


# ---- what's switched off ------------------------------------------------------------------

def load_off():
    try:
        with open(path("off.json")) as f:
            off = json.load(f)
        return {k: v for k, v in off.items() if k in IDS and isinstance(v, (int, float))}
    except (OSError, ValueError):
        return {}


def save_off(off):
    write_atomic("off.json", json.dumps(off) + "\n")
    lines = [
        "# HELP app_switched_off 1 while the app is switched off on purpose with App controls (sanathupadhya.com/controls/).",
        "# TYPE app_switched_off gauge",
    ]
    lines += ['app_switched_off{app="%s"} %d' % (a, 1 if a in off else 0) for a in IDS]
    write_atomic("metrics/app_switch.prom", "\n".join(lines) + "\n")


def read_periods():
    rows = []
    try:
        with open(path("off-periods.tsv")) as f:
            for line in f:
                p = line.rstrip("\n").split("\t")
                if len(p) == 3 and p[0] in IDS and p[1].isdigit() and (p[2] == "" or p[2].isdigit()):
                    rows.append(p)
    except OSError:
        pass
    return rows


def write_periods(rows):
    cutoff = time.time() - PERIOD_KEEP
    rows = [r for r in rows if r[2] == "" or int(r[2]) >= cutoff]
    write_atomic("off-periods.tsv", "".join("\t".join(r) + "\n" for r in rows))


def switched_off(app, since):
    off = load_off()
    if app not in off:
        off[app] = int(since)
        save_off(off)
        rows = read_periods()
        if not any(r[0] == app and r[2] == "" for r in rows):
            rows.append([app, str(int(since)), ""])
        write_periods(rows)


def switched_on(app, at):
    off = load_off()
    if app in off:
        del off[app]
        save_off(off)
    rows = read_periods()
    for r in rows:
        if r[0] == app and r[2] == "":
            r[2] = str(int(at))
    write_periods(rows)


def add_log(app, what, result):
    line = "%s\t%s\t%s\t%s\n" % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), app, what, result)
    try:
        with open(path("log.tsv")) as f:
            lines = f.readlines()
    except OSError:
        lines = []
    lines = (lines + [line])[-LOG_KEEP:]
    write_atomic("log.tsv", "".join(lines))
    log("%s %s: %s" % (what, app, result))


def recent_log(n=10):
    try:
        with open(path("log.tsv")) as f:
            lines = f.readlines()[-n:]
    except OSError:
        return []
    out = []
    for line in reversed(lines):
        p = line.rstrip("\n").split("\t")
        if len(p) == 4:
            out.append({"at": p[0], "app": p[1], "what": p[2], "result": p[3]})
    return out


# ---- the apps themselves ------------------------------------------------------------------

def appctl(*args, timeout=120):
    r = subprocess.run(APPCTL + list(args), capture_output=True, text=True, timeout=timeout)
    if r.returncode != 0:
        raise RuntimeError((r.stderr or r.stdout).strip()[:300] or "appctl failed (%d)" % r.returncode)
    return r.stdout


def refresh():
    """Asks appctl how the apps are. An app that's marked off but runs again (a new release
    started it, say) is marked on."""
    global status, status_at
    try:
        got = json.loads(appctl("status", timeout=30))
    except (RuntimeError, ValueError, subprocess.TimeoutExpired) as e:
        log("status failed: %s" % e)
        return
    with lock:
        status = {a: got[a] for a in IDS if isinstance(got.get(a), dict)}
        status_at = time.time()
        for app, since in load_off().items():
            s = status.get(app, {})
            if app not in busy and s.get("total", 0) > 0 and s.get("running") == s.get("total"):
                switched_on(app, time.time())
                add_log(app, "on", "started outside App controls")


def healthy(app):
    _, _, host, port, health = next(a for a in APPS if a[0] == app)
    req = urllib.request.Request("http://%s:%d%s" % (HEALTH_HOST, port + PORT_SHIFT, health), headers={"Host": host})
    try:
        with no_proxy.open(req, timeout=4) as r:
            return 200 <= r.status < 300
    except Exception:
        return False


def run_switch(app, to_on):
    try:
        appctl("start" if to_on else "stop", app, timeout=300)
        if to_on:
            deadline = time.time() + HEALTH_WAIT
            while time.time() < deadline and not healthy(app):
                time.sleep(HEALTH_EVERY)
            ok = healthy(app)
            with lock:
                switched_on(app, time.time())
                add_log(app, "on", "health check passed" if ok else "started, but its health check hasn't answered yet")
                if not ok:
                    problem[app] = "Started, but its health check hasn't answered yet."
        else:
            with lock:
                add_log(app, "off", "stopped")
    except Exception as e:  # appctl failed or timed out: say so on the page
        with lock:
            if not to_on:
                switched_on(app, time.time())  # it may still be running: don't call it off
            problem[app] = "Couldn't %s it: %s" % ("start" if to_on else "stop", e)
            add_log(app, "on" if to_on else "off", "failed: %s" % e)
    finally:
        with lock:
            busy.pop(app, None)
        refresh()


def server_memory():
    vals = {}
    try:
        with open(MEMINFO) as f:
            for line in f:
                m = re.match(r"(\w+):\s+(\d+) kB", line)
                if m:
                    vals[m.group(1)] = int(m.group(2)) * 1024
    except OSError:
        return None
    if "MemTotal" not in vals or "MemAvailable" not in vals:
        return None
    return {"total": vals["MemTotal"], "used": vals["MemTotal"] - vals["MemAvailable"]}


def app_state(app, off):
    if app in busy:
        return busy[app]
    s = status.get(app)
    if s is None:
        return "unknown"
    if s["running"] == 0 and app in off:
        return "off"
    if s["total"] > 0 and s["running"] == s["total"]:
        return "on"
    return "down"   # stopped or half running, and not by a switch here


# ---- who's asking -------------------------------------------------------------------------

def token_ok(header):
    try:
        with open(TOKEN_FILE) as f:
            expected = f.read().strip().lower()
    except OSError:
        expected = ""
    m = re.fullmatch(r"Bearer\s+(\S{1,512})", (header or "").strip())
    given = hashlib.sha256((m.group(1) if m else "").encode()).hexdigest()
    # Always compare, so a missing token file or header takes as long as a wrong one.
    same = hmac.compare_digest(given, expected if re.fullmatch(r"[0-9a-f]{64}", expected) else "0" * 64)
    return bool(m) and bool(re.fullmatch(r"[0-9a-f]{64}", expected)) and same


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "app-switch"
    sys_version = ""

    def log_message(self, fmt, *args):  # no request log: nothing about visitors is kept
        pass

    def client(self):
        # Caddy sets X-Forwarded-For to the visitor's address; nothing else reaches 127.0.0.1.
        return (self.headers.get("X-Forwarded-For") or self.client_address[0]).split(",")[0].strip()

    def send(self, code, body, extra=None):
        data = (json.dumps(body) + "\n").encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def owner(self):
        """True for the owner; otherwise answers 401 or 429 itself and returns False."""
        now = time.time()
        ip = self.client()
        with lock:
            recent = [t for t in failures.get(ip, []) if now - t < TRY_WINDOW]
            failures[ip] = recent
            if len(recent) >= TRIES and now - recent[-1] < LOCK_FOR:
                wait = int(LOCK_FOR - (now - recent[-1])) + 1
                self.send(429, {"status": "locked", "retryAfter": wait}, {"Retry-After": str(wait)})
                return False
        if token_ok(self.headers.get("Authorization")):
            with lock:
                failures.pop(ip, None)
            return True
        with lock:
            failures.setdefault(ip, []).append(now)
            left = max(0, TRIES - len(failures[ip]))
            if len(failures) > 10000:  # don't let a flood of addresses grow this forever
                failures.clear()
        self.send(401, {"status": "wrong-token", "triesLeft": left})
        return False

    def do_GET(self):
        if self.path == "/api/apps/state":
            with lock:
                off = load_off()
                apps = {a: ("off" if a in off or a in busy else "on") for a in IDS}
            return self.send(200, {"apps": apps})
        if self.path == "/api/apps":
            if not self.owner():
                return
            if time.time() - status_at > 5:
                refresh()
            with lock:
                off = load_off()
                apps = [{
                    "id": a, "name": NAMES[a], "host": h,
                    "state": app_state(a, off),
                    "memory": status.get(a, {}).get("memory") or 0,
                    "offSince": off.get(a),
                    "problem": problem.get(a),
                } for a, _, h, _, _ in APPS]
            return self.send(200, {"apps": apps, "server": server_memory(), "log": recent_log()})
        self.send(404, {"status": "not-found"})

    def do_POST(self):
        m = re.fullmatch(r"/api/apps/([a-z]+)/(start|stop)", self.path)
        if not m or m.group(1) not in IDS:
            return self.send(404, {"status": "not-found"})
        if not self.owner():
            return
        app, action = m.groups()
        with lock:
            if app in busy:
                return self.send(409, {"status": "busy", "state": busy[app]})
            busy[app] = "starting" if action == "start" else "stopping"
            problem.pop(app, None)
            if action == "stop":
                # Marked off before the stop begins, so the Cricket Predictor's and Mind Palace's
                # own deploy timers (which skip an app listed in off.json) can't catch it half
                # stopped and start it again.
                switched_off(app, time.time())
        threading.Thread(target=run_switch, args=(app, action == "start"), daemon=True).start()
        self.send(202, {"status": "accepted", "state": busy[app]})

    def do_PUT(self):
        self.send(405, {"status": "method-not-allowed"})

    do_DELETE = do_PATCH = do_PUT


def main():
    os.makedirs(path("metrics"), exist_ok=True)
    os.chmod(path("metrics"), 0o755)
    save_off(load_off())  # the metrics file exists from the start, all 0 unless off.json says
    refresh()

    def loop():
        while True:
            time.sleep(REFRESH_EVERY)
            refresh()
    threading.Thread(target=loop, daemon=True).start()

    host, port = LISTEN.rsplit(":", 1)
    srv = http.server.ThreadingHTTPServer((host, int(port)), Handler)
    srv.daemon_threads = True
    log("app-switch listening on %s" % LISTEN)
    srv.serve_forever()


if __name__ == "__main__":
    main()
