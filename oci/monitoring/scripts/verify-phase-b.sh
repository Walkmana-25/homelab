#!/usr/bin/env bash
set -euo pipefail
umask 077

ENV_FILE="${ENV_FILE:-/opt/monitoring/.env}"
OCI_CLI_BIN="${OCI_CLI_BIN:-oci}"
DOMAINS="grafana.lapis-dev.work vm-ingest.lapis-dev.work loki-ingest.lapis-dev.work"
EXPECTED_IP=""
CHECK_DB=false
CHECK_S3=false
CHECK_BACKUP_UPLOAD=false

pass_count=0
warn_count=0
fail_count=0
skip_count=0

usage() {
  cat <<'EOF'
Usage: verify-phase-b.sh [OPTIONS]

Run non-destructive Phase B readiness checks on the OCI monitoring VM.

Options:
  --env-file PATH        Path to .env file (default: ${ENV_FILE:-/opt/monitoring/.env})
  --domains "d1 d2 ..."  Space-separated DNS names to verify
                         (default: "grafana.lapis-dev.work vm-ingest.lapis-dev.work loki-ingest.lapis-dev.work")
  --expected-ip IP       Verify DNS A records resolve to this IPv4 address
  --check-db             Verify HeatWave MySQL TCP 3306, TLS SELECT 1, and mysqldump --no-tablespaces
  --check-s3             Verify Loki bucket S3 compatibility (SigV4 PUT -> GET -> DELETE probe)
  --check-backup-upload  Opt-in: upload _phase-b-probe.txt via instance_principal to backup bucket
                         (not deleted automatically because least-privilege policy denies OBJECT_DELETE)
  --all                  Enable --check-db, --check-s3, and --check-backup-upload
  -h, --help             Show this help message

Notes:
  - Secrets are never printed.
  - If --env-file does not exist, host and DNS checks still run and DB/S3/backup checks are skipped.
EOF
}

pass() {
  pass_count=$((pass_count + 1))
  printf '[PASS] %s\n' "$1"
}

warn() {
  warn_count=$((warn_count + 1))
  printf '[WARN] %s\n' "$1"
}

fail() {
  fail_count=$((fail_count + 1))
  printf '[FAIL] %s\n' "$1"
}

skip() {
  skip_count=$((skip_count + 1))
  printf '[SKIP] %s\n' "$1"
}

info() {
  printf '[INFO] %s\n' "$1"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file)
      [[ $# -ge 2 ]] || { echo "Error: --env-file requires a value" >&2; exit 2; }
      ENV_FILE="$2"
      shift 2
      ;;
    --domains)
      [[ $# -ge 2 ]] || { echo "Error: --domains requires a value" >&2; exit 2; }
      DOMAINS="$2"
      shift 2
      ;;
    --expected-ip)
      [[ $# -ge 2 ]] || { echo "Error: --expected-ip requires a value" >&2; exit 2; }
      EXPECTED_IP="$2"
      shift 2
      ;;
    --check-db)
      CHECK_DB=true
      shift
      ;;
    --check-s3)
      CHECK_S3=true
      shift
      ;;
    --check-backup-upload)
      CHECK_BACKUP_UPLOAD=true
      shift
      ;;
    --all)
      CHECK_DB=true
      CHECK_S3=true
      CHECK_BACKUP_UPLOAD=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

env_loaded=false
if [[ -f "${ENV_FILE}" ]]; then
  set -a
  # shellcheck source=/dev/null
  . "${ENV_FILE}"
  set +a
  env_loaded=true
  info "Loaded environment file: ${ENV_FILE}"
else
  info "Environment file not found (${ENV_FILE}); running host and DNS checks only"
fi

VM_DATA_DIR="${VM_DATA_DIR:-/srv/monitoring/vmdata}"
LOKI_DATA_DIR="${LOKI_DATA_DIR:-/srv/monitoring/lokidata}"

echo "=== Host Checks ==="

arch="$(uname -m)"
if [[ "${arch}" == "aarch64" ]]; then
  pass "Architecture is ${arch}"
else
  warn "Architecture is ${arch} (expected aarch64 for VM.Standard.A1.Flex)"
fi

if command -v free >/dev/null 2>&1; then
  info "Memory summary:"
  free -m | sed 's/^/       /'
else
  warn "free command not found"
fi

zram_active=false
if [[ -r /proc/swaps ]] && grep -q '/dev/zram' /proc/swaps; then
  zram_active=true
fi
if command -v zramctl >/dev/null 2>&1; then
  zram_out="$(zramctl --noheadings 2>/dev/null || true)"
  if [[ -n "${zram_out}" ]]; then
    zram_active=true
    info "zramctl output:"
    printf '%s\n' "${zram_out}" | sed 's/^/       /'
  fi
fi
if [[ "${zram_active}" == "true" ]]; then
  pass "zram swap device is active"
else
  warn "No active zram device detected (recommended: 2-3 GB lz4)"
fi

if command -v df >/dev/null 2>&1; then
  root_avail_kb="$(df -Pk / | awk 'NR==2 {print $4}')"
  root_avail_gib=$((root_avail_kb / 1024 / 1024))
  info "Root filesystem (/) free space: ${root_avail_gib} GiB"

  if [[ -d "${VM_DATA_DIR}" ]]; then
    vm_avail_kb="$(df -Pk "${VM_DATA_DIR}" | awk 'NR==2 {print $4}')"
    vm_avail_gib=$((vm_avail_kb / 1024 / 1024))
    if ((vm_avail_gib >= 35)); then
      pass "${VM_DATA_DIR} has ${vm_avail_gib} GiB free (>= 35 GiB recommended for 180d retention)"
    else
      warn "${VM_DATA_DIR} has only ${vm_avail_gib} GiB free (< 35 GiB recommended for 180d retention)"
    fi
  else
    warn "${VM_DATA_DIR} does not exist yet"
  fi
else
  warn "df command not found"
fi

if [[ -d "${LOKI_DATA_DIR}" ]]; then
  loki_owner="$(stat -c '%u:%g' "${LOKI_DATA_DIR}")"
  if [[ "${loki_owner}" == "10001:10001" ]]; then
    pass "${LOKI_DATA_DIR} owner is ${loki_owner}"
  else
    fail "${LOKI_DATA_DIR} owner is ${loki_owner} (expected 10001:10001 for grafana/loki:3.7.9)"
  fi
else
  warn "${LOKI_DATA_DIR} does not exist yet (create with chown 10001:10001 and chmod 0750)"
fi

echo "=== Command & Runtime Checks ==="

for cmd in docker nginx certbot mysql mysqldump htpasswd curl jq python3; do
  if command -v "${cmd}" >/dev/null 2>&1; then
    pass "Command available: ${cmd} ($(command -v "${cmd}"))"
  else
    warn "Command missing: ${cmd}"
  fi
done

if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  pass "Docker Compose plugin available"
else
  warn "Docker Compose plugin missing or unavailable"
fi

if command -v chronyc >/dev/null 2>&1; then
  pass "Command available: chronyc ($(command -v chronyc))"
elif command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet chrony; then
  pass "systemd service active: chrony"
else
  warn "chrony/chronyc not detected or not active"
fi

if command -v "${OCI_CLI_BIN}" >/dev/null 2>&1; then
  pass "OCI CLI available: ${OCI_CLI_BIN} ($(command -v "${OCI_CLI_BIN}"))"
else
  warn "OCI CLI missing: ${OCI_CLI_BIN} (install venv at /opt/oci-cli and symlink /usr/local/bin/oci)"
fi

if [[ -x /opt/oci-cli/bin/python3 ]] && /opt/oci-cli/bin/python3 -c 'import oci' >/dev/null 2>&1; then
  pass "OCI Python SDK importable from /opt/oci-cli/bin/python3"
elif command -v python3 >/dev/null 2>&1 && python3 -c 'import oci' >/dev/null 2>&1; then
  pass "OCI Python SDK importable from system python3"
else
  warn "OCI Python SDK (import oci) not found in /opt/oci-cli/bin/python3 or python3"
fi

if [[ -f /etc/docker/daemon.json ]]; then
  info "/etc/docker/daemon.json exists (left untouched because monitoring_oci_configure_docker_daemon defaults to false)"
else
  info "/etc/docker/daemon.json does not exist (per-service log rotation is configured in compose.yaml)"
fi

echo "=== DNS Checks ==="

for domain in ${DOMAINS}; do
  resolved="$(getent ahostsv4 "${domain}" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ',' | sed 's/,$//' || true)"
  if [[ -z "${resolved}" ]]; then
    fail "DNS A record unresolved for ${domain}"
  elif [[ -n "${EXPECTED_IP}" ]]; then
    if [[ ",${resolved}," == *",${EXPECTED_IP},"* ]]; then
      pass "DNS ${domain} -> ${resolved} (matches expected ${EXPECTED_IP})"
    else
      fail "DNS ${domain} -> ${resolved} (expected ${EXPECTED_IP})"
    fi
  else
    pass "DNS ${domain} -> ${resolved}"
  fi
done

echo "=== HeatWave MySQL Checks ==="

if [[ "${CHECK_DB}" != "true" ]]; then
  skip "HeatWave MySQL checks skipped (pass --check-db to enable)"
elif [[ "${env_loaded}" != "true" ]]; then
  skip "HeatWave MySQL checks skipped (env file missing: ${ENV_FILE})"
else
  missing_db_vars=false
  for var_name in GF_DATABASE_HOST GF_DATABASE_NAME GF_DATABASE_USER GF_DATABASE_PASSWORD; do
    if [[ -z "${!var_name:-}" ]]; then
      fail "Missing required env var for DB check: ${var_name}"
      missing_db_vars=true
    fi
  done

  if [[ "${missing_db_vars}" == "false" ]]; then
    if [[ "${GF_DATABASE_HOST}" == *:* ]]; then
      db_host="${GF_DATABASE_HOST%:*}"
      db_port="${GF_DATABASE_HOST##*:}"
    else
      db_host="${GF_DATABASE_HOST}"
      db_port="3306"
    fi

    if command -v python3 >/dev/null 2>&1 && DB_CHECK_HOST="${db_host}" DB_CHECK_PORT="${db_port}" python3 - <<'PY'
import os
import socket
import sys

host = os.environ["DB_CHECK_HOST"]
port = int(os.environ["DB_CHECK_PORT"])
try:
    with socket.create_connection((host, port), timeout=5):
        sys.exit(0)
except OSError:
    sys.exit(1)
PY
    then
      pass "TCP reachability succeeded: ${db_host}:${db_port}"
    else
      fail "TCP reachability failed: ${db_host}:${db_port}"
    fi

    if command -v mysql >/dev/null 2>&1; then
      if MYSQL_PWD="${GF_DATABASE_PASSWORD}" mysql \
        --host="${db_host}" \
        --port="${db_port}" \
        --user="${GF_DATABASE_USER}" \
        --ssl-mode=REQUIRED \
        --database="${GF_DATABASE_NAME}" \
        --batch --skip-column-names \
        -e "SELECT 1;" >/dev/null 2>&1; then
        pass "MySQL TLS SELECT 1 succeeded on ${db_host}:${db_port}/${GF_DATABASE_NAME}"
      else
        fail "MySQL TLS SELECT 1 failed on ${db_host}:${db_port}/${GF_DATABASE_NAME}"
      fi
    else
      fail "mysql command not found for DB check"
    fi

    if command -v mysqldump >/dev/null 2>&1; then
      if MYSQL_PWD="${GF_DATABASE_PASSWORD}" mysqldump \
        --single-transaction \
        --no-tablespaces \
        --set-gtid-purged=OFF \
        --host="${db_host}" \
        --port="${db_port}" \
        --user="${GF_DATABASE_USER}" \
        --ssl-mode=REQUIRED \
        "${GF_DATABASE_NAME}" >/dev/null 2>&1; then
        pass "mysqldump --no-tablespaces succeeded for ${GF_DATABASE_NAME}"
      else
        fail "mysqldump --no-tablespaces failed for ${GF_DATABASE_NAME}"
      fi
    else
      fail "mysqldump command not found for DB check"
    fi
  fi
fi

echo "=== Loki Object Storage (S3 Compatibility) Checks ==="

if [[ "${CHECK_S3}" != "true" ]]; then
  skip "Loki S3 compatibility checks skipped (pass --check-s3 to enable)"
elif [[ "${env_loaded}" != "true" ]]; then
  skip "Loki S3 compatibility checks skipped (env file missing: ${ENV_FILE})"
else
  missing_s3_vars=false
  for var_name in OCI_S3_ENDPOINT OCI_REGION OCI_LOKI_BUCKET OCI_S3_ACCESS_KEY_ID OCI_S3_SECRET_ACCESS_KEY; do
    if [[ -z "${!var_name:-}" ]]; then
      fail "Missing required env var for S3 check: ${var_name}"
      missing_s3_vars=true
    fi
  done

  if [[ "${missing_s3_vars}" == "false" ]]; then
    if ! command -v python3 >/dev/null 2>&1; then
      fail "python3 command not found for S3 SigV4 probe"
    elif OCI_S3_ENDPOINT="${OCI_S3_ENDPOINT}" \
      OCI_REGION="${OCI_REGION}" \
      OCI_LOKI_BUCKET="${OCI_LOKI_BUCKET}" \
      OCI_S3_ACCESS_KEY_ID="${OCI_S3_ACCESS_KEY_ID}" \
      OCI_S3_SECRET_ACCESS_KEY="${OCI_S3_SECRET_ACCESS_KEY}" \
      python3 - <<'PY'
import datetime
import hashlib
import hmac
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request


def sign(key, msg):
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()


def signature_key(secret_key, date_stamp, region, service):
    k_date = sign(("AWS4" + secret_key).encode("utf-8"), date_stamp)
    k_region = sign(k_date, region)
    k_service = sign(k_region, service)
    return sign(k_service, "aws4_request")


def s3_request(method, endpoint, region, bucket, object_key, access_key, secret_key, body=b""):
    parsed = urllib.parse.urlparse(endpoint.rstrip("/"))
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        raise ValueError("Invalid OCI_S3_ENDPOINT scheme or host")

    base_path = parsed.path.rstrip("/")
    raw_path = "{0}/{1}/{2}".format(base_path, bucket.strip("/"), object_key.lstrip("/"))
    canonical_uri = urllib.parse.quote(raw_path, safe="/-_.~")
    url = "{0}://{1}{2}".format(parsed.scheme, parsed.netloc, canonical_uri)

    now = datetime.datetime.now(datetime.timezone.utc)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    date_stamp = now.strftime("%Y%m%d")
    payload_hash = hashlib.sha256(body).hexdigest()

    canonical_headers = (
        "host:{0}\n"
        "x-amz-content-sha256:{1}\n"
        "x-amz-date:{2}\n"
    ).format(parsed.netloc, payload_hash, amz_date)
    signed_headers = "host;x-amz-content-sha256;x-amz-date"
    canonical_request = "\n".join(
        [method, canonical_uri, "", canonical_headers, signed_headers, payload_hash]
    )

    service = "s3"
    credential_scope = "{0}/{1}/{2}/aws4_request".format(date_stamp, region, service)
    string_to_sign = "\n".join(
        [
            "AWS4-HMAC-SHA256",
            amz_date,
            credential_scope,
            hashlib.sha256(canonical_request.encode("utf-8")).hexdigest(),
        ]
    )
    signing_key = signature_key(secret_key, date_stamp, region, service)
    signature = hmac.new(signing_key, string_to_sign.encode("utf-8"), hashlib.sha256).hexdigest()

    authorization = (
        "AWS4-HMAC-SHA256 Credential={0}/{1}, "
        "SignedHeaders={2}, Signature={3}"
    ).format(access_key, credential_scope, signed_headers, signature)

    headers = {
        "x-amz-date": amz_date,
        "x-amz-content-sha256": payload_hash,
        "Authorization": authorization,
    }
    data = body if method == "PUT" else None
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=15) as resp:
        return resp.status, resp.read()


def main():
    endpoint = os.environ["OCI_S3_ENDPOINT"].strip()
    region = os.environ["OCI_REGION"].strip()
    bucket = os.environ["OCI_LOKI_BUCKET"].strip()
    access_key = os.environ["OCI_S3_ACCESS_KEY_ID"].strip()
    secret_key = os.environ["OCI_S3_SECRET_ACCESS_KEY"].strip()

    object_key = "phase-b-probe-{0}.txt".format(int(time.time()))
    payload = "phase-b-s3-probe-{0}\n".format(int(time.time())).encode("utf-8")
    uploaded = False
    delete_ok = True

    try:
        status, _ = s3_request("PUT", endpoint, region, bucket, object_key, access_key, secret_key, payload)
        print("       S3 PUT {0}: HTTP {1}".format(object_key, status))
        if status not in (200, 201, 204):
            return 1
        uploaded = True

        status, content = s3_request("GET", endpoint, region, bucket, object_key, access_key, secret_key)
        print("       S3 GET {0}: HTTP {1}".format(object_key, status))
        if status != 200 or content != payload:
            print("       S3 GET content mismatch", file=sys.stderr)
            return 1
    except urllib.error.HTTPError as exc:
        print("       S3 HTTP error: HTTP {0}".format(exc.code), file=sys.stderr)
        return 1
    except Exception as exc:
        print("       S3 request error: {0}".format(type(exc).__name__), file=sys.stderr)
        return 1
    finally:
        if uploaded:
            try:
                status, _ = s3_request("DELETE", endpoint, region, bucket, object_key, access_key, secret_key)
                print("       S3 DELETE {0}: HTTP {1}".format(object_key, status))
                if status not in (200, 204):
                    delete_ok = False
            except urllib.error.HTTPError as exc:
                print("       S3 DELETE HTTP error: HTTP {0}".format(exc.code), file=sys.stderr)
                delete_ok = False
            except Exception as exc:
                print("       S3 DELETE request error: {0}".format(type(exc).__name__), file=sys.stderr)
                delete_ok = False

    return 0 if delete_ok else 1


if __name__ == "__main__":
    sys.exit(main())
PY
    then
      pass "Loki bucket S3 compatibility PUT -> GET -> DELETE succeeded (${OCI_LOKI_BUCKET})"
    else
      fail "Loki bucket S3 compatibility PUT -> GET -> DELETE failed (${OCI_LOKI_BUCKET})"
    fi
  fi
fi

echo "=== Grafana Backup Bucket Upload Check ==="

if [[ "${CHECK_BACKUP_UPLOAD}" != "true" ]]; then
  skip "Backup bucket upload skipped (pass --check-backup-upload to enable opt-in probe)"
elif [[ "${env_loaded}" != "true" ]]; then
  skip "Backup bucket upload skipped (env file missing: ${ENV_FILE})"
else
  missing_backup_vars=false
  for var_name in OCI_BACKUP_BUCKET OCI_BACKUP_PREFIX; do
    if [[ -z "${!var_name:-}" ]]; then
      fail "Missing required env var for backup upload check: ${var_name}"
      missing_backup_vars=true
    fi
  done

  if [[ "${missing_backup_vars}" == "false" ]]; then
    if ! command -v "${OCI_CLI_BIN}" >/dev/null 2>&1; then
      fail "OCI CLI not found: ${OCI_CLI_BIN}"
    else
      probe_file="$(mktemp)"
      trap 'rm -f -- "${probe_file}"' EXIT
      printf 'phase-b-backup-probe %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "${probe_file}"
      probe_name="${OCI_BACKUP_PREFIX%/}/_phase-b-probe.txt"

      if "${OCI_CLI_BIN}" os object put \
        --auth instance_principal \
        --bucket-name "${OCI_BACKUP_BUCKET}" \
        --name "${probe_name}" \
        --file "${probe_file}" \
        --force >/dev/null 2>&1; then
        pass "Backup bucket upload succeeded via instance_principal: ${OCI_BACKUP_BUCKET}/${probe_name}"
        info "Probe object ${probe_name} is left in place (least-privilege policy denies OBJECT_DELETE); it will be removed by the 30-day Lifecycle rule or manually via OCI Console."
      else
        fail "Backup bucket upload failed via instance_principal: ${OCI_BACKUP_BUCKET}/${probe_name}"
      fi
    fi
  fi
fi

printf '\nSummary: PASS=%d WARN=%d FAIL=%d SKIP=%d\n' \
  "${pass_count}" "${warn_count}" "${fail_count}" "${skip_count}"

if ((fail_count > 0)); then
  exit 1
fi
