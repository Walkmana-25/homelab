#!/usr/bin/env bash
set -euo pipefail
umask 077

ENV_FILE="${ENV_FILE:-/opt/monitoring/.env}"

set -a
# shellcheck source=/dev/null
. "${ENV_FILE}"
set +a

: "${GF_DATABASE_HOST:?GF_DATABASE_HOST is required}"
: "${GF_DATABASE_NAME:?GF_DATABASE_NAME is required}"
: "${GF_DATABASE_USER:?GF_DATABASE_USER is required}"
: "${GF_DATABASE_PASSWORD:?GF_DATABASE_PASSWORD is required}"
: "${OCI_BACKUP_BUCKET:?OCI_BACKUP_BUCKET is required}"
: "${OCI_BACKUP_PREFIX:?OCI_BACKUP_PREFIX is required}"

if [[ "${GF_DATABASE_HOST}" == *:* ]]; then
  db_host="${GF_DATABASE_HOST%:*}"
  db_port="${GF_DATABASE_HOST##*:}"
else
  db_host="${GF_DATABASE_HOST}"
  db_port="3306"
fi

tmpfile="$(mktemp)"
trap 'rm -f -- "${tmpfile}"' EXIT

MYSQL_PWD="${GF_DATABASE_PASSWORD}" mysqldump \
  --single-transaction \
  --set-gtid-purged=OFF \
  --host="${db_host}" \
  --port="${db_port}" \
  --user="${GF_DATABASE_USER}" \
  --ssl-mode=REQUIRED \
  "${GF_DATABASE_NAME}" | gzip -c > "${tmpfile}"

# The backup bucket Lifecycle rule enforces the 30-day retention period.
oci os object put \
  --auth instance_principal \
  --bucket-name "${OCI_BACKUP_BUCKET}" \
  --name "${OCI_BACKUP_PREFIX}/$(date -u +%Y-%m-%d).sql.gz" \
  --file "${tmpfile}" \
  --force
