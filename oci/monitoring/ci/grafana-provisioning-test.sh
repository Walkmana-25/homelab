#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE="docker.io/grafana/grafana:13.3.2"
container_id=""

cleanup() {
  if [[ -n "${container_id}" ]]; then
    docker rm -f "${container_id}" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

docker pull "${IMAGE}" >/dev/null

container_id="$(docker run -d \
  -p 127.0.0.1::3000 \
  -e GF_SECURITY_ADMIN_PASSWORD=admin \
  -e DISCORD_WEBHOOK_URL=https://discord.example.invalid/api/webhooks/test \
  -v "${ROOT}/grafana/provisioning:/etc/grafana/provisioning:ro" \
  -v "${ROOT}/grafana/dashboards:/var/lib/grafana/dashboards:ro" \
  "${IMAGE}")"

port="$(docker port "${container_id}" 3000/tcp | sed -n '1s/.*://p')"
base_url="http://127.0.0.1:${port}"

healthy=false
for ((attempt = 1; attempt <= 60; attempt++)); do
  if curl -fsS "${base_url}/api/health" >/dev/null 2>&1; then
    healthy=true
    break
  fi
  sleep 1
done

if [[ "${healthy}" != "true" ]]; then
  echo "Grafana did not become healthy within 60 seconds" >&2
  docker logs "${container_id}" >&2 || true
  exit 1
fi

grafana_api() {
  local path="$1"
  curl -fsS -u "admin:admin" "${base_url}${path}"
}

datasources_json="$(grafana_api /api/datasources)"
if ! jq -e '
  ([.[] | select(.uid == "victoriametrics" and .isDefault == true)] | length == 1)
  and
  ([.[] | select(.uid == "loki")] | length == 1)
' <<<"${datasources_json}" >/dev/null; then
  echo "Datasource check failed: expected default victoriametrics and loki datasources" >&2
  exit 1
fi
echo "Datasources: victoriametrics is default; loki is present"

contact_points_json="$(grafana_api /api/v1/provisioning/contact-points)"
if ! jq -e '[.. | objects | select(.uid? == "discord-receiver")] | length >= 1' <<<"${contact_points_json}" >/dev/null; then
  echo "Contact point check failed: receiver uid discord-receiver is missing" >&2
  exit 1
fi
echo "Contact points: discord-receiver is present"

policies_json="$(grafana_api /api/v1/provisioning/policies)"
if ! jq -e '.receiver == "discord-alerts"' <<<"${policies_json}" >/dev/null; then
  echo "Notification policy check failed: root receiver is not discord-alerts" >&2
  exit 1
fi
echo "Notification policy: root receiver is discord-alerts"

rules_json="$(grafana_api /api/v1/provisioning/alert-rules)"
if [[ "$(jq -r 'type' <<<"${rules_json}")" != "array" ]]; then
  echo "Alert rules check failed: provisioning API did not return an array" >&2
  exit 1
fi
rule_count="$(jq 'length' <<<"${rules_json}")"
unpaused_count="$(jq '[.[] | select(.isPaused != true)] | length' <<<"${rules_json}")"
echo "Alert rules: ${rule_count} total, ${unpaused_count} unpaused"
if ((rule_count < 24)); then
  echo "Alert rules check failed: expected at least 24 rules" >&2
  exit 1
fi
if ((unpaused_count != 0)); then
  echo "Alert rules check failed: all rules must be paused" >&2
  exit 1
fi

dashboards_json="$(grafana_api '/api/search?type=dash-db&limit=500')"
dashboard_count="$(jq 'length' <<<"${dashboards_json}")"
echo "Dashboards: ${dashboard_count} found"
if ((dashboard_count != 26)); then
  echo "Dashboard check failed: expected exactly 26 dashboards" >&2
  exit 1
fi

echo "Grafana provisioning smoke test passed"
