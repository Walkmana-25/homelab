#!/usr/bin/env bash
set -euo pipefail
umask 077

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"

cleanup() {
  if [[ -n "${work:-}" && "${work}" == /tmp/* ]]; then
    rm -rf -- "${work}"
  fi
}
trap cleanup EXIT

cp -a "${ROOT}/." "${work}/"

tmp_env="${work}/test.env"
cp "${ROOT}/.env.example" "${tmp_env}"
cp "${tmp_env}" "${work}/.env"

mkdir -p "${work}/secrets"
printf '%s\n' 'dummy-grafana-admin-password' > "${work}/secrets/grafana_admin_password"
chmod 600 "${work}/secrets/grafana_admin_password"

test -f "${ROOT}/nginx/monitoring.conf.example"
echo "nginx example: present"

docker compose \
  --project-directory "${work}" \
  --env-file "${tmp_env}" \
  -f "${work}/compose.yaml" \
  config -q
echo "docker compose config: valid"

docker run --rm \
  --env-file "${tmp_env}" \
  -v "${ROOT}/loki:/etc/loki:ro" \
  docker.io/grafana/loki:3.7.9 \
  -config.file=/etc/loki/loki-config.yaml \
  -config.expand-env=true \
  -verify-config
echo "Loki config: valid"

yamllint -d "{extends: default, rules: {line-length: disable, truthy: {check-keys: false}, document-start: disable}}" "${ROOT}"
echo "yamllint: valid"

while IFS= read -r -d '' json_file; do
  jq empty "${json_file}"
done < <(find "${ROOT}/grafana/dashboards" -type f -name '*.json' -print0)
echo "dashboard JSON: valid"

while IFS= read -r -d '' shell_file; do
  bash -n "${shell_file}"
done < <(find "${ROOT}" -type f -name '*.sh' -print0)
echo "shell syntax: valid"

"${ROOT}/ci/grafana-provisioning-test.sh"

echo "OCI monitoring validation passed"
