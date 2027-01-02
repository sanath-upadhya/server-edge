#!/bin/bash
# Checks monitoring/ end to end against throwaway copies of everything it needs: a dev-mode OpenBao
# with a monitoring-init AppRole and test secrets, empty volumes and networks with test names, and
# a settings file with test values. Starts the stack, then checks through Grafana's API that the
# admin password came from OpenBao, the alert rules and dashboards are provisioned, Loki gets
# container logs labelled by Compose project, and VictoriaMetrics gets the host's and containers'
# metrics. CI runs it; it needs Docker and port 127.0.0.1:3001 free. It never touches the server.
set -euo pipefail

src=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
PROJECT=monitoring-test
export MONITORING_NETWORK=monitoring-test MONITORING_VOLUME_PREFIX=monitoring-test
export MONITORING_ENV_FILE="$work/monitoring.env" MONITORING_OPENBAO_LOGIN_DIR="$work/login"
compose() { docker compose -p "$PROJECT" -f "$src/monitoring/docker-compose.yml" "$@"; }
volumes=(loki-data metrics-data grafana-data alloy-data)
created_openbao_net=false
cleanup() {
  compose down -v --timeout 5 > /dev/null 2>&1 || true
  docker rm -f openbao-test > /dev/null 2>&1 || true
  for v in "${volumes[@]}"; do docker volume rm "${MONITORING_VOLUME_PREFIX}_$v" > /dev/null 2>&1 || true; done
  docker network rm "$MONITORING_NETWORK" > /dev/null 2>&1 || true
  $created_openbao_net && docker network rm openbao > /dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; compose ps -a >&2 || true; compose logs --tail 30 >&2 || true; exit 1; }
ok() { echo "ok: $*"; }

docker network create "$MONITORING_NETWORK" > /dev/null
if ! docker network inspect openbao > /dev/null 2>&1; then
  docker network create openbao > /dev/null
  created_openbao_net=true
fi
for v in "${volumes[@]}"; do docker volume create "${MONITORING_VOLUME_PREFIX}_$v" > /dev/null; done

# A throwaway OpenBao with the same AppRole and secrets as the server's (test values).
docker run -d --name openbao-test --network openbao --network-alias openbao \
  -e BAO_DEV_ROOT_TOKEN_ID=ci-root openbao/openbao:2.7.3 \
  server -dev -dev-listen-address=0.0.0.0:8200 > /dev/null
bao() { docker exec -i -e BAO_ADDR=http://127.0.0.1:8200 -e BAO_TOKEN=ci-root openbao-test bao "$@"; }
for _ in $(seq 30); do bao status > /dev/null 2>&1 && break; sleep 1; done
bao auth enable approle > /dev/null
printf 'path "secret/data/grafana" { capabilities = ["read"] }\npath "secret/data/alerting" { capabilities = ["read"] }\n' |
  bao policy write monitoring-init - > /dev/null
bao write auth/approle/role/monitoring-init token_policies=monitoring-init token_ttl=10m > /dev/null
mkdir -p "$work/login"
bao read -field=role_id auth/approle/role/monitoring-init/role-id > "$work/login/monitoring-init-role-id"
bao write -f -field=secret_id auth/approle/role/monitoring-init/secret-id > "$work/login/monitoring-init-secret-id"
bao kv put secret/grafana admin-password=ci-admin-password > /dev/null
bao kv put secret/alerting smtp-password=ci-smtp-password > /dev/null

cat > "$work/monitoring.env" << 'ENV'
ALERT_EMAIL=alerts@example.invalid
GF_SMTP_HOST=smtp.example.invalid:587
GF_SMTP_FROM_ADDRESS=no-reply@example.invalid
PROBE_SITE_URL=http://example.invalid/
ENV

compose up -d --quiet-pull
ok "the stack starts"

grafana() { curl -fsS -u "admin:ci-admin-password" "http://127.0.0.1:3001$1"; }
for _ in $(seq 90); do grafana /api/health > /dev/null 2>&1 && break; sleep 2; done
grep -q '"database": *"ok"' <<< "$(grafana /api/health 2> /dev/null || true)" || fail "Grafana didn't become healthy with the admin password from OpenBao"
ok "Grafana is up, with the admin password from OpenBao"

rules=$(grafana /api/v1/provisioning/alert-rules | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')
[ "$rules" -ge 30 ] || fail "only $rules alert rules provisioned"
dashboards=$(grafana '/api/search?type=dash-db')
grep -qi overview <<< "$dashboards" || fail "the dashboards aren't provisioned"
ok "$rules alert rules and the dashboards are provisioned"

# Loki, through Grafana's data source: lines from this stack's own containers, labelled by project.
found=false
for _ in $(seq 60); do
  if grep -q "\"$PROJECT\"" <<< "$(grafana "/api/datasources/proxy/uid/loki/loki/api/v1/label/project/values" 2> /dev/null || true)"; then
    found=true
    break
  fi
  sleep 3
done
$found || fail "Loki has no lines with project=\"$PROJECT\""
ok "Loki gets container logs labelled by Compose project"

found=false
for _ in $(seq 40); do
  out=$(grafana "/api/datasources/proxy/uid/metrics/api/v1/query?query=count(up%7Bjob%3D~%22host%7Cvictoriametrics%7Cloki%7Cgrafana%22%7D%3D%3D1)" 2> /dev/null || true)
  if python3 -c 'import json,sys; r=json.loads(sys.argv[1])["data"]["result"]; sys.exit(0 if r and float(r[0]["value"][1]) >= 4 else 1)' "$out" 2> /dev/null; then
    found=true
    break
  fi
  sleep 5
done
$found || fail "VictoriaMetrics doesn't have the host and the monitoring services up"
out=$(grafana "/api/datasources/proxy/uid/metrics/api/v1/query?query=count(container_memory_working_set_bytes%7Bproject%3D%22$PROJECT%22%7D)")
grep -q '"value"' <<< "$out" || fail "no container metrics labelled project=\"$PROJECT\""
ok "VictoriaMetrics gets the host's, the services' and the containers' metrics"

echo "All monitoring checks passed."
