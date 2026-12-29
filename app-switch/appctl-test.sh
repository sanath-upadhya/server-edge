#!/bin/bash
# Checks app-switch/appctl against a stand-in for docker (CI runs it): the right containers in
# the right order, nothing for an unknown app or action, and the status line.
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0
check() { # name expected actual
  if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1"; echo "      expected: $2"; echo "      got:      $3"; fails=$((fails + 1)); fi
}

# The stand-in: answers `ps` from the labels it's given, and logs start and stop.
cat > "$work/docker" <<'SH'
#!/bin/bash
[ "$1" = version ] && exit 0
if [ "$1" = ps ]; then
  project=""; service=""
  for a in "$@"; do
    case "$a" in
      label=com.docker.compose.project=*) project=${a#*=*=} ;;
      label=com.docker.compose.service=*) service=${a#*=*=} ;;
    esac
  done
  case "$project/$service" in
    holdem/backend) echo "aaa backend running" ;;
    holdem/backend-2) echo "bbb backend-2 running" ;;
    holdem/frontend) echo "ccc frontend exited" ;;
    churn/server) echo "ddd server running" ;;
    churn/web) echo "eee web running" ;;
    mind-palace/*) ;;
    cricket/cricket) echo "fff cricket exited" ;;
  esac
  exit 0
fi
echo "$*" >> "$DOCKER_LOG"
SH
chmod +x "$work/docker"
export APPCTL_DOCKER="$work/docker" DOCKER_LOG="$work/log"

./appctl stop poker > /dev/null
check "stop poker: web first, then both backends" "stop ccc bbb aaa" "$(cat "$work/log")"
: > "$work/log"
./appctl start churn > /dev/null
check "start churn: server, then web" "start ddd eee" "$(cat "$work/log")"
: > "$work/log"
check "an app with no containers is an error" "1" "$(./appctl start mind > /dev/null 2>&1; echo $?)"
check "unknown app" "2" "$(./appctl stop site > /dev/null 2>&1; echo $?)"
check "unknown action" "2" "$(./appctl restart poker > /dev/null 2>&1; echo $?)"
check "extra words" "2" "$(./appctl stop poker churn > /dev/null 2>&1; echo $?)"
check "no words" "2" "$(./appctl > /dev/null 2>&1; echo $?)"
check "nothing ran for the refused ones" "" "$(cat "$work/log")"
check "status" '{"poker":{"running":2,"total":3,"memory":0},"churn":{"running":2,"total":2,"memory":0},"cricket":{"running":0,"total":1,"memory":0},"mind":{"running":0,"total":0,"memory":0}}' \
  "$(./appctl status)"

if [ $fails = 0 ]; then echo "All appctl checks passed."; else echo "$fails failed."; exit 1; fi
