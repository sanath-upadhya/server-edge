#!/bin/bash
# Writes /etc/server-edge/monitoring.env (the monitoring stack's settings, no secrets) from the
# alerting and probe settings in the Hold'em app's /etc/holdem/holdem.env, where they lived before
# monitoring moved here. Run once, as root, when moving (README, "Monitoring"). It refuses to
# overwrite an existing file. Prints the result; check it before starting the stack.
#
#   HOLDEM_ENV (default /etc/holdem/holdem.env), MONITORING_ENV (default /etc/server-edge/monitoring.env)
set -euo pipefail

SRC=${HOLDEM_ENV:-/etc/holdem/holdem.env}
OUT=${MONITORING_ENV:-/etc/server-edge/monitoring.env}

[ -r "$SRC" ] || { echo "$SRC isn't readable." >&2; exit 1; }
[ ! -e "$OUT" ] || { echo "$OUT already exists; edit it instead, or move it away first." >&2; exit 1; }

# Read the settings in a subshell, so nothing else in holdem.env reaches this script.
# shellcheck disable=SC1090
vals=$(set -a; . "$SRC"; set +a
  printf 'ALERT_EMAIL=%s\n' "${ALERT_EMAIL:-}"
  printf 'GF_SMTP_HOST=%s\n' "${MAIL_HOST:+${MAIL_HOST}:${MAIL_PORT:-587}}"
  printf 'GF_SMTP_USER=%s\n' "${MAIL_USERNAME:-}"
  printf 'GF_SMTP_FROM_ADDRESS=%s\n' "${ALERT_EMAIL_FROM:-no-reply@poker.sanathupadhya.com}"
  printf 'GF_SMTP_STARTTLS_POLICY=%s\n' "${ALERT_SMTP_STARTTLS_POLICY:-MandatoryStartTLS}"
  printf 'TELEGRAM_CHAT_ID=%s\n' "${TELEGRAM_CHAT_ID:-}"
  printf 'HEALTHCHECKS_HEARTBEAT_URL=%s\n' "${HEALTHCHECKS_HEARTBEAT_URL:-}"
  printf 'ALERT_QUIET_HOURS=%s\n' "${ALERT_QUIET_HOURS-23:00-07:00}"
  printf 'ALERT_TIMEZONE=%s\n' "${ALERT_TIMEZONE:-America/New_York}"
  printf 'PROBE_SITE_URL=%s/\n' "${PUBLIC_ORIGIN:-https://poker.sanathupadhya.com}"
  printf 'PROBE_CHURN_URL=%s\n' "${PROBE_CHURN_URL:-}"
  printf 'PROBE_CRICKET_URL=%s\n' "${PROBE_CRICKET_URL:-}"
  printf 'PROBE_MIND_URL=%s\n' "${PROBE_MIND_URL:-}")

grep -q '^ALERT_EMAIL=.' <<< "$vals" || { echo "$SRC has no ALERT_EMAIL; nothing written." >&2; exit 1; }
grep -q '^GF_SMTP_HOST=.' <<< "$vals" || { echo "$SRC has no MAIL_HOST; nothing written." >&2; exit 1; }

install -d -m 755 "$(dirname "$OUT")"
umask 077
{
  echo "# The monitoring stack's settings (server-edge monitoring/docker-compose.yml lists them)."
  echo "# No secrets: those are in OpenBao. Made from $SRC on $(date -u +%Y-%m-%d)."
  echo "$vals"
} > "$OUT"
cat "$OUT"
