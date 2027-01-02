#!/bin/bash
# Unseals the shared OpenBao (openbao/docker-compose.yml) when it's sealed. OpenBao comes up sealed
# after every start (a reboot, a restart, an image update), and until it's unsealed no app can read
# its secrets, so systemd runs this at boot and every minute (openbao-unseal.timer, systemd/), as
# root from this checkout (/opt/server-edge). See the README, "OpenBao".
#
# It talks to OpenBao's API on 127.0.0.1:8200 with curl, so the host needs no OpenBao CLI. The
# unseal key is read from a root-only file and sent on curl's standard input, never as an argument
# (which any user could see in the process list), and never printed.
#
# Quiet when there's nothing to do. OpenBao not answering (stopped, still starting) isn't an error:
# the next run tries again. An OpenBao that isn't initialised is: it means its data volume is
# missing, and it's never set up from here.
#
#   systemctl start openbao-unseal       unseal now
#   journalctl -u openbao-unseal         what it did
#
# Settings read from the environment (all optional, for tests): OPENBAO_ADDR (default
# http://127.0.0.1:8200), OPENBAO_UNSEAL_KEY_FILE (default /etc/server-edge/openbao/unseal-key).
set -euo pipefail

ADDR=${OPENBAO_ADDR:-http://127.0.0.1:8200}
KEY_FILE=${OPENBAO_UNSEAL_KEY_FILE:-/etc/server-edge/openbao/unseal-key}

if ! status=$(curl -fsS --max-time 5 "$ADDR/v1/sys/seal-status" 2> /dev/null); then
  exit 0
fi
field() { python3 -c 'import json,sys; print(str(json.load(sys.stdin).get(sys.argv[1])).lower())' "$1" <<< "$status"; }

if [ "$(field initialized)" != true ]; then
  echo "OpenBao at $ADDR isn't initialised: its data volume is missing or empty. Nothing was done;" >&2
  echo "see the README, OpenBao. Never initialise it from here." >&2
  exit 1
fi
[ "$(field sealed)" = true ] || exit 0

if [ ! -s "$KEY_FILE" ]; then
  echo "OpenBao is sealed and $KEY_FILE is missing or empty. Put the unseal key there (mode 600)." >&2
  exit 1
fi

key=$(tr -d '\r\n' < "$KEY_FILE")
if ! status=$(printf '{"key":"%s"}' "$key" | curl -fsS --max-time 10 -X PUT --data @- "$ADDR/v1/sys/unseal"); then
  echo "OpenBao refused the unseal request; check the key in $KEY_FILE." >&2
  exit 1
fi
unset key

if [ "$(field sealed)" = true ]; then
  echo "OpenBao took the key but is still sealed; check the key in $KEY_FILE." >&2
  exit 1
fi
echo "Unsealed OpenBao."
