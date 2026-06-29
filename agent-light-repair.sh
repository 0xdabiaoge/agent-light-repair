#!/usr/bin/env bash
set -euo pipefail

SERVICE_NAME="${INCUSHLII_AGENT_SERVICE_NAME:-incushlii-agent}"
CONFIG_FILE="${INCUSHLII_AGENT_CONFIG_FILE:-/etc/incushlii-agent/config.yaml}"
BIN_PATH="${INCUSHLII_AGENT_BIN:-/usr/local/bin/incushlii-agent}"
AGENT_USER="${INCUSHLII_AGENT_USER:-incushlii-agent}"
AGENT_GROUP="${INCUSHLII_AGENT_GROUP:-${AGENT_USER}}"
STATE_DIR="${INCUSHLII_AGENT_STATE_DIR:-/var/lib/incushlii-agent}"
LOG_DIR="${INCUSHLII_AGENT_LOG_DIR:-/var/log/incushlii-agent}"
HELPER_DIR="${INCUSHLII_AGENT_HELPER_DIR:-/usr/local/lib/incushlii-agent}"
UPGRADE_DIR="${INCUSHLII_AGENT_UPGRADE_DIR:-${STATE_DIR}/upgrade}"
UPGRADE_REQUEST_PATH="${INCUSHLII_AGENT_UPGRADE_REQUEST_PATH:-${UPGRADE_DIR}/request.env}"
UPGRADE_RESULT_PATH="${INCUSHLII_AGENT_UPGRADE_RESULT_PATH:-${UPGRADE_DIR}/result.env}"
UPGRADE_HELPER="${INCUSHLII_AGENT_UPGRADE_HELPER:-${HELPER_DIR}/apply-upgrade.sh}"
UPGRADE_SERVICE_NAME="${SERVICE_NAME}-upgrade"
UPGRADE_SERVICE_FILE="${INCUSHLII_UPGRADE_SERVICE_FILE:-/etc/systemd/system/${UPGRADE_SERVICE_NAME}.service}"
UPGRADE_PATH_FILE="${INCUSHLII_UPGRADE_PATH_FILE:-/etc/systemd/system/${UPGRADE_SERVICE_NAME}.path}"
UPGRADE_TIMER_FILE="${INCUSHLII_UPGRADE_TIMER_FILE:-/etc/systemd/system/${UPGRADE_SERVICE_NAME}.timer}"
AGENT_DROPIN_DIR="/etc/systemd/system/${SERVICE_NAME}.service.d"
AGENT_HELPER_ENV_DROPIN="${AGENT_DROPIN_DIR}/05-helper-env.conf"
AGENT_GUARD_DROPIN="${AGENT_DROPIN_DIR}/10-resource-guards.conf"
UPGRADE_DROPIN_DIR="/etc/systemd/system/${UPGRADE_SERVICE_NAME}.service.d"
UPGRADE_RESULT_DROPIN="${UPGRADE_DROPIN_DIR}/05-result-env.conf"
INCUS_RESTART_HELPER="${HELPER_DIR}/restart-incus-if-due.sh"
INCUS_RESTART_CRON="/etc/cron.d/incushlii-incus-restart"

INCUS_RESTART_MODE=""
INCUS_RESTART_BEIJING_TIME=""
ASSUME_YES=0

log() {
  printf '[incushlii-agent-light-repair] %s\n' "$*"
}

fail() {
  printf '[incushlii-agent-light-repair] error: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF_USAGE'
Usage:
  agent-light-repair.sh [options]

Options:
  --incus-restart MODE       skip, off, daily, 1d, 3d, or 7d.
  --beijing-time HH:MM       Beijing time used for Incus restart scheduling.
  --yes                      Do not prompt. Missing Incus restart mode means skip.
  -h, --help                 Show this help.

Examples:
  bash agent-light-repair.sh
  bash agent-light-repair.sh --incus-restart 3d --beijing-time 04:00 --yes
  bash agent-light-repair.sh --incus-restart off --yes
EOF_USAGE
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --incus-restart)
        [ "$#" -ge 2 ] || fail "--incus-restart requires a value"
        INCUS_RESTART_MODE="$2"
        shift 2
        ;;
      --beijing-time)
        [ "$#" -ge 2 ] || fail "--beijing-time requires a value"
        INCUS_RESTART_BEIJING_TIME="$2"
        shift 2
        ;;
      --yes|-y)
        ASSUME_YES=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        fail "unknown option: $1"
        ;;
    esac
  done
}

require_root() {
  [ "$(id -u)" -eq 0 ] || fail "please run as root"
  command -v systemctl >/dev/null 2>&1 || fail "systemctl is required"
}

write_file() {
  local path="$1"
  local mode="$2"
  local owner="$3"
  local tmp

  install -d -m 0755 "$(dirname "${path}")"
  tmp="$(mktemp)"
  cat > "${tmp}"
  install -m "${mode}" -o "${owner%%:*}" -g "${owner##*:}" "${tmp}" "${path}"
  rm -f "${tmp}"
}

ensure_dirs() {
  install -d -m 0755 -o root -g root "${HELPER_DIR}"
  if getent group "${AGENT_GROUP}" >/dev/null 2>&1 && id -u "${AGENT_USER}" >/dev/null 2>&1; then
    install -d -m 0750 -o "${AGENT_USER}" -g "${AGENT_GROUP}" "${STATE_DIR}" "${LOG_DIR}" "${UPGRADE_DIR}"
  else
    install -d -m 0750 "${STATE_DIR}" "${LOG_DIR}" "${UPGRADE_DIR}"
  fi
}

write_upgrade_helper() {
  write_file "${UPGRADE_HELPER}" 0755 root:root <<'EOF_HELPER'
#!/usr/bin/env bash
set -euo pipefail

SERVICE_NAME="${INCUSHLII_AGENT_SERVICE_NAME:-incushlii-agent}"
CONFIG_FILE="${INCUSHLII_AGENT_CONFIG_FILE:-/etc/incushlii-agent/config.yaml}"
BIN_PATH="${INCUSHLII_AGENT_BIN:-/usr/local/bin/incushlii-agent}"
AGENT_USER="${INCUSHLII_AGENT_USER:-incushlii-agent}"
AGENT_GROUP="${INCUSHLII_AGENT_GROUP:-${AGENT_USER}}"
STATE_DIR="${INCUSHLII_AGENT_STATE_DIR:-/var/lib/incushlii-agent}"
UPGRADE_DIR="${INCUSHLII_AGENT_UPGRADE_DIR:-${STATE_DIR}/upgrade}"
REQUEST_PATH="${INCUSHLII_AGENT_UPGRADE_REQUEST_PATH:-${UPGRADE_DIR}/request.env}"
RESULT_PATH="${INCUSHLII_AGENT_UPGRADE_RESULT_PATH:-${UPGRADE_DIR}/result.env}"
LOCK_DIR="${UPGRADE_DIR}/apply.lock"
TEMP_DIR=""
DROP_IN_DIR="/etc/systemd/system/incushlii-agent.service.d"
DROP_IN_PATH="${DROP_IN_DIR}/10-resource-guards.conf"
DROP_IN_CONTENT_HASH="incushlii-agent-unit-guard-v1"

log() {
  echo "[incushlii-agent-upgrade] $*"
}

fail() {
  echo "[incushlii-agent-upgrade] error: $*" >&2
  exit 1
}

cleanup() {
  rm -rf "${LOCK_DIR}"
  if [ -n "${TEMP_DIR}" ]; then
    rm -rf "${TEMP_DIR}"
  fi
}

read_key_value() {
  local path="$1"
  local key="$2"
  local line

  if [ ! -f "${path}" ]; then
    return 0
  fi

  line="$(grep -E "^[[:space:]]*${key}[[:space:]]*[:=]" "${path}" 2>/dev/null | head -n1 || true)"
  if [ -z "${line}" ]; then
    return 0
  fi
  if [[ "${line}" == *=* ]]; then
    line="${line#*=}"
  else
    line="${line#*:}"
  fi
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  line="${line%\"}"
  line="${line#\"}"
  line="${line%\'}"
  line="${line#\'}"
  printf '%s\n' "${line}"
}

sha256_file() {
  local path="$1"

  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${path}" | awk '{print $1}'
    return 0
  fi
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${path}" | awk '{print $1}'
    return 0
  fi
  fail "sha256sum or shasum is required"
}

validate_request() {
  local version="$1"
  local url="$2"
  local sha256="$3"
  local gzip="$4"
  local panel_url
  local panel_origin
  local url_origin

  [[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || fail "invalid version"
  [[ "${sha256}" =~ ^[0-9a-fA-F]{64}$ ]] || fail "invalid sha256"
  [[ "${gzip}" == "true" || "${gzip}" == "false" ]] || fail "invalid gzip flag"

  panel_url="$(read_key_value "${CONFIG_FILE}" "panel_url")"
  panel_origin="$(printf '%s' "${panel_url}" | sed -nE 's#^(https?://[^/]+).*#\1#p')"
  url_origin="$(printf '%s' "${url}" | sed -nE 's#^(https?://[^/]+).*#\1#p')"
  [ -n "${panel_origin}" ] || fail "panel_url is missing"
  [ "${url_origin}" = "${panel_origin}" ] || fail "upgrade url origin mismatch"

  case "${url}" in
    "${panel_origin}/api/agent/binary/incushlii-agent-linux-"*) ;;
    *) fail "upgrade url path is not allowed" ;;
  esac
}

write_result() {
  local status="$1"
  local action="$2"
  local request_id="$3"
  local changed="$4"
  local restart_scheduled="$5"
  local error_message="${6:-}"
  local tmp

  install -d -m 0750 -o "${AGENT_USER}" -g "${AGENT_GROUP}" "${UPGRADE_DIR}"
  tmp="$(mktemp "${UPGRADE_DIR}/.result.XXXXXX")"
  {
    printf 'status=%s\n' "${status}"
    printf 'action=%s\n' "${action}"
    printf 'request_id=%s\n' "${request_id}"
    printf 'changed=%s\n' "${changed}"
    printf 'restart_scheduled=%s\n' "${restart_scheduled}"
    printf 'path=%s\n' "${DROP_IN_PATH}"
    printf 'content_hash=%s\n' "${DROP_IN_CONTENT_HASH}"
    printf 'completed_at=%s\n' "$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
    if [ -n "${error_message}" ]; then
      printf 'error=%s\n' "${error_message}"
    fi
  } > "${tmp}"
  chown "${AGENT_USER}:${AGENT_GROUP}" "${tmp}" 2>/dev/null || true
  chmod 0640 "${tmp}"
  mv -f "${tmp}" "${RESULT_PATH}"
}

apply_unit_guard() {
  [ -f "${REQUEST_PATH}" ] || exit 0

  local action
  local request_id
  local content_hash
  local desired_tmp=""
  local changed="false"
  local restart_scheduled="false"

  action="$(read_key_value "${REQUEST_PATH}" "action")"
  [ "${action}" = "apply_unit_guard" ] || return 1
  request_id="$(read_key_value "${REQUEST_PATH}" "request_id")"
  content_hash="$(read_key_value "${REQUEST_PATH}" "content_hash")"
  if [ -z "${request_id}" ]; then
    write_result failed "${action}" "missing-request-id" false false "request_id is required"
    rm -f "${REQUEST_PATH}"
    return 1
  fi
  if [ "${content_hash}" != "${DROP_IN_CONTENT_HASH}" ]; then
    write_result failed "${action}" "${request_id}" false false "invalid unit guard content hash"
    rm -f "${REQUEST_PATH}"
    return 1
  fi

  desired_tmp="$(mktemp "${UPGRADE_DIR}/.unit-guard.XXXXXX")"
  cat > "${desired_tmp}" <<'EOF_UNIT_GUARD'
[Service]
CPUAccounting=true
CPUQuota=30%
MemoryAccounting=true
MemoryMax=384M
LogRateLimitIntervalSec=30s
LogRateLimitBurst=200
EOF_UNIT_GUARD

  if [ ! -f "${DROP_IN_PATH}" ] || ! cmp -s "${desired_tmp}" "${DROP_IN_PATH}"; then
    install -d -m 0755 "${DROP_IN_DIR}"
    install -m 0644 "${desired_tmp}" "${DROP_IN_PATH}.new"
    mv -f "${DROP_IN_PATH}.new" "${DROP_IN_PATH}"
    changed="true"
  fi
  rm -f "${desired_tmp}"

  if ! systemctl daemon-reload; then
    write_result failed "${action}" "${request_id}" "${changed}" false "systemctl daemon-reload failed"
    rm -f "${REQUEST_PATH}"
    return 1
  fi
  restart_scheduled="true"
  write_result completed "${action}" "${request_id}" "${changed}" "${restart_scheduled}" ""
  systemctl restart "${SERVICE_NAME}" &
  rm -f "${REQUEST_PATH}"
}

apply_upgrade() {
  [ -f "${REQUEST_PATH}" ] || exit 0

  local action
  local version
  local url
  local sha256
  local gzip
  local package_path
  local binary_path
  local actual_sha256

  action="$(read_key_value "${REQUEST_PATH}" "action")"
  if [ -n "${action}" ]; then
    case "${action}" in
      apply_unit_guard)
        apply_unit_guard
        return 0
        ;;
      *)
        fail "unsupported helper action: ${action}"
        ;;
    esac
  fi

  version="$(read_key_value "${REQUEST_PATH}" "version")"
  url="$(read_key_value "${REQUEST_PATH}" "url")"
  sha256="$(read_key_value "${REQUEST_PATH}" "sha256")"
  gzip="$(read_key_value "${REQUEST_PATH}" "gzip")"
  validate_request "${version}" "${url}" "${sha256}" "${gzip}"

  command -v curl >/dev/null 2>&1 || fail "curl is required"
  install -d -m 0750 -o "${AGENT_USER}" -g "${AGENT_GROUP}" "${UPGRADE_DIR}"
  TEMP_DIR="$(mktemp -d "${UPGRADE_DIR}/apply.XXXXXX")"
  package_path="${TEMP_DIR}/package"
  binary_path="${TEMP_DIR}/incushlii-agent"

  log "download ${version}"
  curl -fsSL "${url}" -o "${package_path}"
  actual_sha256="$(sha256_file "${package_path}")"
  [ "${actual_sha256}" = "${sha256}" ] || fail "sha256 mismatch"

  if [ "${gzip}" = "true" ]; then
    command -v gzip >/dev/null 2>&1 || fail "gzip is required"
    gzip -dc "${package_path}" > "${binary_path}"
  else
    mv "${package_path}" "${binary_path}"
  fi
  chmod 0755 "${binary_path}"

  if [ -f "${BIN_PATH}" ]; then
    cp -f "${BIN_PATH}" "${BIN_PATH}.bak"
  fi
  install -m 0755 "${binary_path}" "${BIN_PATH}.new"
  mv -f "${BIN_PATH}.new" "${BIN_PATH}"
  log "installed ${version}"

  systemctl restart "${SERVICE_NAME}"
  rm -f "${REQUEST_PATH}"
}

install -d -m 0750 -o "${AGENT_USER}" -g "${AGENT_GROUP}" "${UPGRADE_DIR}"
if ! mkdir "${LOCK_DIR}" 2>/dev/null; then
  log "another upgrade helper is running"
  exit 0
fi
trap cleanup EXIT

apply_upgrade
EOF_HELPER
}

write_agent_dropins() {
  write_file "${AGENT_HELPER_ENV_DROPIN}" 0644 root:root <<EOF_AGENT_ENV
[Service]
Environment=INCUSHLII_AGENT_STATE_DIR=${STATE_DIR}
Environment=INCUSHLII_AGENT_UPGRADE_REQUEST_PATH=${UPGRADE_REQUEST_PATH}
Environment=INCUSHLII_AGENT_UPGRADE_RESULT_PATH=${UPGRADE_RESULT_PATH}
Environment=INCUSHLII_AGENT_UPGRADE_HELPER=${UPGRADE_HELPER}
ReadWritePaths=${STATE_DIR} ${LOG_DIR}
EOF_AGENT_ENV

  write_file "${AGENT_GUARD_DROPIN}" 0644 root:root <<'EOF_AGENT_GUARD'
[Service]
CPUAccounting=true
CPUQuota=30%
MemoryAccounting=true
MemoryMax=384M
LogRateLimitIntervalSec=30s
LogRateLimitBurst=200
EOF_AGENT_GUARD
}

write_upgrade_units() {
  write_file "${UPGRADE_SERVICE_FILE}" 0644 root:root <<EOF_UPGRADE_SERVICE
[Unit]
Description=Apply Host Agent upgrade
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
Environment=INCUSHLII_AGENT_SERVICE_NAME=${SERVICE_NAME}
Environment=INCUSHLII_AGENT_CONFIG_FILE=${CONFIG_FILE}
Environment=INCUSHLII_AGENT_BIN=${BIN_PATH}
Environment=INCUSHLII_AGENT_USER=${AGENT_USER}
Environment=INCUSHLII_AGENT_GROUP=${AGENT_GROUP}
Environment=INCUSHLII_AGENT_STATE_DIR=${STATE_DIR}
Environment=INCUSHLII_AGENT_UPGRADE_DIR=${UPGRADE_DIR}
Environment=INCUSHLII_AGENT_UPGRADE_REQUEST_PATH=${UPGRADE_REQUEST_PATH}
Environment=INCUSHLII_AGENT_UPGRADE_RESULT_PATH=${UPGRADE_RESULT_PATH}
ExecStart=${UPGRADE_HELPER}
EOF_UPGRADE_SERVICE

  write_file "${UPGRADE_PATH_FILE}" 0644 root:root <<EOF_UPGRADE_PATH
[Unit]
Description=Watch Host Agent upgrade requests

[Path]
PathChanged=${UPGRADE_REQUEST_PATH}
Unit=${UPGRADE_SERVICE_NAME}.service

[Install]
WantedBy=multi-user.target
EOF_UPGRADE_PATH

  write_file "${UPGRADE_TIMER_FILE}" 0644 root:root <<EOF_UPGRADE_TIMER
[Unit]
Description=Poll Host Agent upgrade requests

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
AccuracySec=30s
Unit=${UPGRADE_SERVICE_NAME}.service

[Install]
WantedBy=timers.target
EOF_UPGRADE_TIMER

  write_file "${UPGRADE_RESULT_DROPIN}" 0644 root:root <<EOF_UPGRADE_DROPIN
[Service]
Environment=INCUSHLII_AGENT_UPGRADE_RESULT_PATH=${UPGRADE_RESULT_PATH}
EOF_UPGRADE_DROPIN
}

normalize_restart_mode() {
  local raw
  raw="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "${raw}" in
    ""|skip)
      printf 'skip\n'
      ;;
    off|none|no|disable|disabled|0)
      printf 'off\n'
      ;;
    daily|day|1|1d)
      printf '1\n'
      ;;
    3|3d)
      printf '3\n'
      ;;
    7|7d|weekly)
      printf '7\n'
      ;;
    *)
      fail "invalid Incus restart mode: ${raw}; use skip, off, daily, 3d, or 7d"
      ;;
  esac
}

validate_hhmm() {
  local value="$1"
  [[ "${value}" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || fail "invalid Beijing time: ${value}; expected HH:MM"
}

detect_local_timezone() {
  local timezone=""
  if command -v timedatectl >/dev/null 2>&1; then
    timezone="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
  fi
  if [ -z "${timezone}" ] || [ "${timezone}" = "n/a" ]; then
    timezone="$(cat /etc/timezone 2>/dev/null || true)"
  fi
  if [ -z "${timezone}" ] && [ -L /etc/localtime ]; then
    timezone="$(readlink /etc/localtime | sed -n 's#.*zoneinfo/##p')"
  fi
  if [ -z "${timezone}" ]; then
    timezone="UTC"
  fi
  printf '%s\n' "${timezone}"
}

convert_beijing_time_to_local_cron() {
  local beijing_time="$1"
  local local_timezone="$2"
  local beijing_date

  beijing_date="$(TZ=Asia/Shanghai date +%F)"
  if command -v python3 >/dev/null 2>&1; then
    python3 - "${beijing_time}" "${local_timezone}" <<'PY'
from datetime import datetime
import sys

try:
    from zoneinfo import ZoneInfo
except Exception:
    ZoneInfo = None

beijing_time = sys.argv[1]
local_timezone = sys.argv[2] or "UTC"

if ZoneInfo is None:
    raise SystemExit(2)

hour, minute = [int(part) for part in beijing_time.split(":", 1)]
today = datetime.now(ZoneInfo("Asia/Shanghai")).date()
beijing_dt = datetime(today.year, today.month, today.day, hour, minute, tzinfo=ZoneInfo("Asia/Shanghai"))
try:
    local_zone = ZoneInfo(local_timezone)
except Exception:
    local_zone = ZoneInfo("UTC")
local_dt = beijing_dt.astimezone(local_zone)
print(local_dt.strftime("%M|%H|%Y-%m-%d %H:%M:%S %Z"))
PY
    return 0
  fi

  TZ="${local_timezone}" date -d "TZ=\"Asia/Shanghai\" ${beijing_date} ${beijing_time}:00" '+%M|%H|%Y-%m-%d %H:%M:%S %Z'
}

write_incus_restart_helper() {
  write_file "${INCUS_RESTART_HELPER}" 0755 root:root <<'EOF_INCUS_HELPER'
#!/usr/bin/env bash
set -euo pipefail

INTERVAL_DAYS="${INCUSHLII_INCUS_RESTART_INTERVAL_DAYS:-1}"
TARGET_BEIJING_TIME="${INCUSHLII_INCUS_RESTART_BEIJING_TIME:-}"
STATE_DIR="${INCUSHLII_AGENT_STATE_DIR:-/var/lib/incushlii-agent}"
LOG_DIR="${INCUSHLII_AGENT_LOG_DIR:-/var/log/incushlii-agent}"
LAST_RUN_PATH="${STATE_DIR}/incus-restart-last"
LOCK_DIR="/run/incushlii-incus-restart.lock"
LOG_PATH="${LOG_DIR}/incus-restart.log"

log() {
  install -d -m 0755 "${LOG_DIR}"
  printf '[%s] %s\n' "$(date -Is)" "$*" >> "${LOG_PATH}"
}

if ! [[ "${INTERVAL_DAYS}" =~ ^[0-9]+$ ]] || [ "${INTERVAL_DAYS}" -lt 1 ]; then
  log "invalid interval: ${INTERVAL_DAYS}"
  exit 1
fi
if [ -n "${TARGET_BEIJING_TIME}" ]; then
  if ! [[ "${TARGET_BEIJING_TIME}" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
    log "invalid Beijing time: ${TARGET_BEIJING_TIME}"
    exit 1
  fi
  current_beijing_time="$(TZ=Asia/Shanghai date +%H:%M)"
  if [ "${current_beijing_time}" != "${TARGET_BEIJING_TIME}" ]; then
    exit 0
  fi
fi

if ! mkdir "${LOCK_DIR}" 2>/dev/null; then
  exit 0
fi
trap 'rmdir "${LOCK_DIR}" 2>/dev/null || true' EXIT

install -d -m 0750 "${STATE_DIR}"
now="$(date +%s)"
last_run="0"
if [ -f "${LAST_RUN_PATH}" ]; then
  last_run="$(cat "${LAST_RUN_PATH}" 2>/dev/null || printf '0')"
fi
if ! [[ "${last_run}" =~ ^[0-9]+$ ]]; then
  last_run="0"
fi

interval_seconds=$((INTERVAL_DAYS * 86400))
elapsed=$((now - last_run))
if [ "${elapsed}" -ge 0 ] && [ "${elapsed}" -lt "${interval_seconds}" ]; then
  log "skip Incus restart; elapsed=${elapsed}s interval=${interval_seconds}s"
  exit 0
fi

restart_unit=""
if command -v systemctl >/dev/null 2>&1; then
  for unit in incus.service snap.incus.daemon.service lxd.service snap.lxd.daemon.service; do
    if systemctl list-unit-files "${unit}" --no-legend 2>/dev/null | grep -q "^${unit}[[:space:]]"; then
      restart_unit="${unit}"
      break
    fi
    if systemctl status "${unit}" >/dev/null 2>&1; then
      restart_unit="${unit}"
      break
    fi
  done
fi

if [ -n "${restart_unit}" ]; then
  log "restart ${restart_unit}"
  systemctl restart "${restart_unit}"
elif command -v service >/dev/null 2>&1 && service incus status >/dev/null 2>&1; then
  log "restart incus via service"
  service incus restart
elif command -v service >/dev/null 2>&1 && service lxd status >/dev/null 2>&1; then
  log "restart lxd via service"
  service lxd restart
else
  log "no Incus/LXD service found"
  exit 1
fi

if command -v incus >/dev/null 2>&1; then
  incus admin waitready --timeout 60 >/dev/null 2>&1 || log "incus waitready timed out"
fi

date +%s > "${LAST_RUN_PATH}"
chmod 0640 "${LAST_RUN_PATH}" 2>/dev/null || true
log "Incus restart completed"
EOF_INCUS_HELPER
}

configure_incus_restart_cron() {
  local normalized_mode
  local interval_days
  local local_timezone
  local converted
  local minute
  local hour
  local local_description

  normalized_mode="$(normalize_restart_mode "${INCUS_RESTART_MODE}")"
  if [ "${normalized_mode}" = "skip" ]; then
    log "Incus scheduled restart unchanged"
    return 0
  fi
  if [ "${normalized_mode}" = "off" ]; then
    rm -f "${INCUS_RESTART_CRON}"
    log "Incus scheduled restart disabled"
    return 0
  fi

  interval_days="${normalized_mode}"
  if [ -z "${INCUS_RESTART_BEIJING_TIME}" ]; then
    if [ "${ASSUME_YES}" -eq 1 ]; then
      fail "--beijing-time is required when --incus-restart is ${INCUS_RESTART_MODE}"
    fi
    read -r -p "Beijing time for Incus restart [04:00]: " INCUS_RESTART_BEIJING_TIME
    INCUS_RESTART_BEIJING_TIME="${INCUS_RESTART_BEIJING_TIME:-04:00}"
  fi
  validate_hhmm "${INCUS_RESTART_BEIJING_TIME}"

  local_timezone="$(detect_local_timezone)"
  converted="$(convert_beijing_time_to_local_cron "${INCUS_RESTART_BEIJING_TIME}" "${local_timezone}")"
  IFS='|' read -r minute hour local_description <<EOF_CONVERTED
${converted}
EOF_CONVERTED

  write_incus_restart_helper
  write_file "${INCUS_RESTART_CRON}" 0644 root:root <<EOF_CRON
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# Managed by IncusHlii Agent light repair.
# Beijing time: ${INCUS_RESTART_BEIJING_TIME}
# Host timezone: ${local_timezone}
# Host local equivalent when generated: ${local_description}
# Runs every hour at the matching local minute; the helper only restarts when current Beijing time matches.
${minute} * * * * root INCUSHLII_INCUS_RESTART_INTERVAL_DAYS=${interval_days} INCUSHLII_INCUS_RESTART_BEIJING_TIME=${INCUS_RESTART_BEIJING_TIME} INCUSHLII_AGENT_STATE_DIR=${STATE_DIR} INCUSHLII_AGENT_LOG_DIR=${LOG_DIR} ${INCUS_RESTART_HELPER}
EOF_CRON

  if systemctl list-unit-files cron.service --no-legend 2>/dev/null | grep -q '^cron.service'; then
    systemctl enable --now cron.service >/dev/null 2>&1 || true
  elif systemctl list-unit-files crond.service --no-legend 2>/dev/null | grep -q '^crond.service'; then
    systemctl enable --now crond.service >/dev/null 2>&1 || true
  fi

  log "Incus restart cron installed: every ${interval_days} day(s), Beijing ${INCUS_RESTART_BEIJING_TIME}, host ${local_timezone}, cron minute ${minute}"
}

prompt_incus_restart() {
  if [ -n "${INCUS_RESTART_MODE}" ] || [ "${ASSUME_YES}" -eq 1 ] || [ ! -t 0 ]; then
    INCUS_RESTART_MODE="${INCUS_RESTART_MODE:-skip}"
    return 0
  fi

  cat <<'EOF_PROMPT'
Configure scheduled Incus restart?
  skip  leave current cron unchanged
  off   disable existing Incus restart cron
  daily restart once every day
  3d    restart once every 3 days
  7d    restart once every 7 days
EOF_PROMPT
  read -r -p "Choose [skip/daily/3d/7d/off, default skip]: " INCUS_RESTART_MODE
  INCUS_RESTART_MODE="${INCUS_RESTART_MODE:-skip}"
}

repair_agent() {
  [ -f "${CONFIG_FILE}" ] || log "warning: config file not found: ${CONFIG_FILE}"
  [ -x "${BIN_PATH}" ] || log "warning: agent binary not found or not executable: ${BIN_PATH}"

  ensure_dirs
  write_upgrade_helper
  write_agent_dropins
  write_upgrade_units

  systemctl daemon-reload
  systemctl enable --now "${UPGRADE_SERVICE_NAME}.path" >/dev/null 2>&1 || true
  systemctl enable --now "${UPGRADE_SERVICE_NAME}.timer" >/dev/null 2>&1 || true
  systemctl restart "${SERVICE_NAME}.service"

  log "Agent helper, systemd guard drop-ins, and upgrade units repaired"
}

main() {
  parse_args "$@"
  require_root
  prompt_incus_restart
  repair_agent
  configure_incus_restart_cron
  log "done"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
