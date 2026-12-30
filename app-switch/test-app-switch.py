#!/usr/bin/env python3
"""Checks app-switch.py against stand-ins: a fake appctl that keeps each app's containers in a
file, and small health servers for the apps. CI runs it (python3 app-switch/test-app-switch.py);
it needs nothing but Python 3 and free ports 23000, 23200, 23400, 23500 and 23600."""

import hashlib
import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
TOKEN = "a-long-random-owner-token-for-tests-only-0123456789"
BASE = "http://127.0.0.1:23600"
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

FAKE_APPCTL = r"""#!/bin/bash
# Stand-in for appctl: $FAKE_DIR/<app> holds "running total memory".
set -euo pipefail
d=$FAKE_DIR
case "$1" in
  status)
    printf '{'; first=1
    for a in poker churn cricket mind; do
      read -r r t m < "$d/$a"
      [ $first = 1 ] || printf ','; first=0
      printf '"%s":{"running":%d,"total":%d,"memory":%d}' "$a" "$r" "$t" "$m"
    done; printf '}\n' ;;
  start) read -r r t m < "$d/$2"; echo "$t $t $m" > "$d/$2"; echo "start $2" >> "$d/calls"; [ -f "$d/up-$2" ] || touch "$d/up-$2" ;;
  stop)  read -r r t m < "$d/$2"; echo "0 $t $m" > "$d/$2"; echo "stop $2" >> "$d/calls"; rm -f "$d/up-$2" ;;
  *) exit 2 ;;
esac
"""


def health_server(port, fake_dir, app):
    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            up = os.path.exists(os.path.join(fake_dir, "up-" + app))
            self.send_response(200 if up else 503)
            self.end_headers()
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


def call(method, path, token=None, ip="203.0.113.7"):
    req = urllib.request.Request(BASE + path, method=method, headers={"X-Forwarded-For": ip})
    if token is not None:
        req.add_header("Authorization", "Bearer " + token)
    try:
        with opener.open(req, timeout=10) as r:
            return r.status, json.loads(r.read())
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read())


def wait_for(fn, seconds=10):
    end = time.time() + seconds
    while time.time() < end:
        v = fn()
        if v:
            return v
        time.sleep(0.1)
    return fn()


class AppSwitchTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp()
        cls.fake = os.path.join(cls.tmp, "fake")
        cls.state = os.path.join(cls.tmp, "state")
        os.makedirs(cls.fake)
        for app, mem in [("poker", 900), ("churn", 700), ("cricket", 500), ("mind", 400)]:
            with open(os.path.join(cls.fake, app), "w") as f:
                f.write("2 2 %d\n" % mem)
            open(os.path.join(cls.fake, "up-" + app), "w").close()
        appctl = os.path.join(cls.tmp, "appctl")
        with open(appctl, "w") as f:
            f.write(FAKE_APPCTL)
        os.chmod(appctl, 0o755)
        token_file = os.path.join(cls.tmp, "token.sha256")
        with open(token_file, "w") as f:
            f.write(hashlib.sha256(TOKEN.encode()).hexdigest() + "\n")
        meminfo = os.path.join(cls.tmp, "meminfo")
        with open(meminfo, "w") as f:
            f.write("MemTotal:        8000000 kB\nMemFree:          100000 kB\nMemAvailable:    3000000 kB\n")
        cls.servers = [health_server(p + 20000, cls.fake, a)
                       for a, p in [("poker", 3000), ("churn", 3200), ("cricket", 3400), ("mind", 3500)]]
        env = dict(os.environ, APP_SWITCH_LISTEN="127.0.0.1:23600", APP_SWITCH_STATE=cls.state,
                   APP_SWITCH_TOKEN_FILE=token_file, APP_SWITCH_APPCTL=appctl, APP_SWITCH_MEMINFO=meminfo,
                   APP_SWITCH_HEALTH_WAIT="5", APP_SWITCH_HEALTH_EVERY="0.2", APP_SWITCH_REFRESH_EVERY="0.5",
                   APP_SWITCH_PORT_SHIFT="20000", FAKE_DIR=cls.fake)
        cls.proc = subprocess.Popen([sys.executable, "-I", os.path.join(HERE, "app-switch.py")], env=env,
                                    stderr=subprocess.PIPE, text=True)
        if not wait_for(lambda: cls._up(), 10):
            raise RuntimeError("app-switch didn't start: " + (cls.proc.stderr.read() if cls.proc.poll() is not None else ""))

    @staticmethod
    def _up():
        try:
            return call("GET", "/api/apps/state")[0] == 200
        except OSError:
            return False

    @classmethod
    def tearDownClass(cls):
        cls.proc.terminate()
        cls.proc.wait(5)
        for s in cls.servers:
            s.shutdown()
        shutil.rmtree(cls.tmp)

    def metric(self, app):
        with open(os.path.join(self.state, "metrics", "app_switch.prom")) as f:
            for line in f:
                if line.startswith('app_switched_off{app="%s"}' % app):
                    return int(line.split()[-1])

    def test_1_public_state_needs_no_token(self):
        code, body = call("GET", "/api/apps/state")
        self.assertEqual(code, 200)
        self.assertEqual(body, {"apps": {"poker": "on", "churn": "on", "cricket": "on", "mind": "on"}})
        self.assertEqual(self.metric("poker"), 0)

    def test_2_owner_endpoints_need_the_token(self):
        self.assertEqual(call("GET", "/api/apps")[0], 401)
        self.assertEqual(call("GET", "/api/apps", token="wrong", ip="198.51.100.1")[0], 401)
        self.assertEqual(call("POST", "/api/apps/poker/stop", ip="198.51.100.2")[0], 401)
        self.assertEqual(call("POST", "/api/apps/poker/stop", token="Bearer x", ip="198.51.100.2")[0], 401)
        with open(os.path.join(self.fake, "poker")) as f:
            self.assertEqual(f.read().split()[0], "2", "nothing was stopped")

    def test_3_details_with_the_token(self):
        code, body = call("GET", "/api/apps", token=TOKEN)
        self.assertEqual(code, 200)
        self.assertEqual([a["id"] for a in body["apps"]], ["poker", "churn", "cricket", "mind"])
        self.assertEqual(body["apps"][0]["state"], "on")
        self.assertEqual(body["apps"][0]["memory"], 900)
        self.assertEqual(body["server"], {"total": 8192000000, "used": 5120000000})

    def test_4_unknown_apps_and_actions_are_refused(self):
        self.assertEqual(call("POST", "/api/apps/site/stop", token=TOKEN)[0], 404)
        self.assertEqual(call("POST", "/api/apps/poker/restart", token=TOKEN)[0], 404)
        self.assertEqual(call("POST", "/api/apps/poker%20churn/stop", token=TOKEN)[0], 404)
        self.assertEqual(call("PUT", "/api/apps/poker/stop", token=TOKEN)[0], 405)
        self.assertEqual(call("GET", "/api/apps/../../etc/passwd", token=TOKEN)[0], 404)

    def test_5_switch_off_then_on(self):
        code, body = call("POST", "/api/apps/cricket/stop", token=TOKEN)
        self.assertEqual((code, body["state"]), (202, "stopping"))
        with open(os.path.join(self.state, "off.json")) as f:
            self.assertIn("cricket", json.load(f), "listed before the stop, for the deploy timers")
        self.assertTrue(wait_for(lambda: call("GET", "/api/apps/state")[1]["apps"]["cricket"] == "off"))
        self.assertTrue(wait_for(lambda: call("GET", "/api/apps", token=TOKEN)[1]["apps"][2]["state"] == "off"))
        self.assertEqual(self.metric("cricket"), 1)
        with open(os.path.join(self.state, "off-periods.tsv")) as f:
            p = f.read().split("\n")[0].split("\t")
        self.assertEqual((p[0], p[2]), ("cricket", ""))

        code, _ = call("POST", "/api/apps/cricket/start", token=TOKEN)
        self.assertEqual(code, 202)
        self.assertEqual(call("POST", "/api/apps/cricket/start", token=TOKEN)[0], 409, "one switch at a time")
        self.assertTrue(wait_for(lambda: call("GET", "/api/apps/state")[1]["apps"]["cricket"] == "on"))
        self.assertEqual(self.metric("cricket"), 0)
        with open(os.path.join(self.state, "off-periods.tsv")) as f:
            p = f.read().split("\n")[0].split("\t")
        self.assertTrue(p[2].isdigit(), "the off period is closed")
        log = call("GET", "/api/apps", token=TOKEN)[1]["log"]
        self.assertEqual([(e["app"], e["what"]) for e in log[:2]], [("cricket", "on"), ("cricket", "off")])
        self.assertEqual(log[0]["result"], "health check passed")

    def test_6_started_elsewhere_counts_as_on(self):
        call("POST", "/api/apps/mind/stop", token=TOKEN)
        self.assertTrue(wait_for(lambda: call("GET", "/api/apps", token=TOKEN)[1]["apps"][3]["state"] == "off"))
        with open(os.path.join(self.fake, "mind"), "w") as f:  # a deploy ran `up -d`
            f.write("2 2 400\n")
        self.assertTrue(wait_for(lambda: call("GET", "/api/apps/state")[1]["apps"]["mind"] == "on"))
        self.assertEqual(call("GET", "/api/apps", token=TOKEN)[1]["log"][0]["result"], "started outside App controls")

    def test_7_crashed_is_down_not_off(self):
        with open(os.path.join(self.fake, "churn"), "w") as f:
            f.write("0 2 0\n")
        self.assertTrue(wait_for(lambda: call("GET", "/api/apps", token=TOKEN)[1]["apps"][1]["state"] == "down"))
        self.assertEqual(call("GET", "/api/apps/state")[1]["apps"]["churn"], "on", "visitors see the real check")
        with open(os.path.join(self.fake, "churn"), "w") as f:
            f.write("2 2 700\n")

    def test_8_five_wrong_tokens_lock_the_address(self):
        ip = "192.0.2.50"
        for i in range(5):
            code, body = call("GET", "/api/apps", token="nope", ip=ip)
            self.assertEqual((code, body["triesLeft"]), (401, 4 - i))
        code, body = call("GET", "/api/apps", token=TOKEN, ip=ip)
        self.assertEqual((code, body["status"]), (429, "locked"), "even the right token waits")
        self.assertEqual(call("GET", "/api/apps", token=TOKEN, ip="192.0.2.51")[0], 200, "other addresses aren't")


if __name__ == "__main__":
    unittest.main(verbosity=2)
