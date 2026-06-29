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
  printf '[incushlii-agent-light-repair] 错误：%s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF_USAGE'
用法：
  agent-light-repair.sh [选项]

脚本说明：
  这个脚本用于轻量修复旧节点的 Host Agent，不会重跑完整安装流程。
  默认会刷新 Agent 的 root 辅助脚本、systemd 保护配置和升级监听服务。
  如果 Incus 自动重启选择“不修改”，脚本只更新 Agent 相关配置。

会做的事情：
  1. 刷新 /usr/local/lib/incushlii-agent/apply-upgrade.sh。
  2. 给 incushlii-agent.service 附加 systemd drop-in 配置。
  3. 给 Agent 附加 CPU/内存/日志保护：CPUQuota=30%、MemoryMax=384M、日志限速。
  4. 刷新 incushlii-agent-upgrade 的 service、path、timer，方便后续面板下发升级或保护修复任务。
  5. 执行 systemctl daemon-reload，并重启 incushlii-agent。

不会做的事情：
  1. 不重新安装或重新注册 Agent。
  2. 不修改 agent_id、agent_secret、panel_url 等面板连接配置。
  3. 不删除实例、容器、镜像、存储池、网络或用户数据。
  4. 不修改 Incus 配置；只有你主动选择 Incus 自动重启时，才会写入对应 cron。

Incus 自动重启说明：
  这是可选项，用于定期重启 Incus/LXD 服务，缓解部分节点长期运行后 Incus 异常高占用的问题。
  重启时间统一按北京时间填写；脚本会读取宿主机时区，并在 cron 中按当前北京时间判断是否执行。
  选择“不修改”时，不会新增、修改或删除 Incus 自动重启配置。
  选择“关闭”时，会删除本脚本创建的 Incus 自动重启 cron。

选项：
  --incus-restart 周期       Incus 自动重启周期：不修改、关闭、每天、3天、7天。
  --beijing-time HH:MM       Incus 自动重启时间，按北京时间填写，例如 04:00。
  --yes                      非交互执行；未指定 Incus 重启周期时默认不修改。
  -h, --help                 显示帮助。

示例：
  bash agent-light-repair.sh
  bash agent-light-repair.sh --incus-restart 3天 --beijing-time 04:00 --yes
  bash agent-light-repair.sh --incus-restart 关闭 --yes
EOF_USAGE
}

print_repair_notice() {
  cat <<'EOF_NOTICE'
脚本执行说明：
  本脚本会轻量修复 Host Agent 的辅助脚本、systemd 保护配置和升级监听服务。
  会给 Agent 附加 CPU/内存/日志保护：CPUQuota=30%、MemoryMax=384M、日志限速。
  不会重装或重新注册 Agent，不会修改 agent_id、agent_secret、panel_url。
  不会删除实例、容器、镜像、存储池、网络或用户数据。
  Incus 自动重启是可选项；选择“不修改”时，只更新 Agent 相关配置，不修改 Incus 自动重启。

EOF_NOTICE
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --incus-restart)
        [ "$#" -ge 2 ] || fail "--incus-restart 需要填写参数值"
        INCUS_RESTART_MODE="$2"
        shift 2
        ;;
      --beijing-time)
        [ "$#" -ge 2 ] || fail "--beijing-time 需要填写北京时间，例如 04:00"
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
        fail "未知选项：$1"
        ;;
    esac
  done
}

require_root() {
  [ "$(id -u)" -eq 0 ] || fail "请使用 root 用户执行"
  command -v systemctl >/dev/null 2>&1 || fail "当前系统缺少 systemctl"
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
  echo "[incushlii-agent-upgrade] 错误：$*" >&2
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
  fail "缺少 sha256sum 或 shasum"
}

validate_request() {
  local version="$1"
  local url="$2"
  local sha256="$3"
  local gzip="$4"
  local panel_url
  local panel_origin
  local url_origin

  [[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || fail "版本格式无效"
  [[ "${sha256}" =~ ^[0-9a-fA-F]{64}$ ]] || fail "sha256 格式无效"
  [[ "${gzip}" == "true" || "${gzip}" == "false" ]] || fail "gzip 标记无效"

  panel_url="$(read_key_value "${CONFIG_FILE}" "panel_url")"
  panel_origin="$(printf '%s' "${panel_url}" | sed -nE 's#^(https?://[^/]+).*#\1#p')"
  url_origin="$(printf '%s' "${url}" | sed -nE 's#^(https?://[^/]+).*#\1#p')"
  [ -n "${panel_origin}" ] || fail "Agent 配置缺少 panel_url"
  [ "${url_origin}" = "${panel_origin}" ] || fail "升级地址来源与面板地址不一致"

  case "${url}" in
    "${panel_origin}/api/agent/binary/incushlii-agent-linux-"*) ;;
    *) fail "升级地址路径不允许" ;;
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
    write_result failed "${action}" "missing-request-id" false false "缺少 request_id"
    rm -f "${REQUEST_PATH}"
    return 1
  fi
  if [ "${content_hash}" != "${DROP_IN_CONTENT_HASH}" ]; then
    write_result failed "${action}" "${request_id}" false false "systemd 保护配置标识不匹配"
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
    write_result failed "${action}" "${request_id}" "${changed}" false "systemctl daemon-reload 执行失败"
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
        fail "不支持的辅助脚本动作：${action}"
        ;;
    esac
  fi

  version="$(read_key_value "${REQUEST_PATH}" "version")"
  url="$(read_key_value "${REQUEST_PATH}" "url")"
  sha256="$(read_key_value "${REQUEST_PATH}" "sha256")"
  gzip="$(read_key_value "${REQUEST_PATH}" "gzip")"
  validate_request "${version}" "${url}" "${sha256}" "${gzip}"

  command -v curl >/dev/null 2>&1 || fail "缺少 curl"
  install -d -m 0750 -o "${AGENT_USER}" -g "${AGENT_GROUP}" "${UPGRADE_DIR}"
  TEMP_DIR="$(mktemp -d "${UPGRADE_DIR}/apply.XXXXXX")"
  package_path="${TEMP_DIR}/package"
  binary_path="${TEMP_DIR}/incushlii-agent"

  log "下载 ${version}"
  curl -fsSL "${url}" -o "${package_path}"
  actual_sha256="$(sha256_file "${package_path}")"
  [ "${actual_sha256}" = "${sha256}" ] || fail "sha256 校验不一致"

  if [ "${gzip}" = "true" ]; then
    command -v gzip >/dev/null 2>&1 || fail "缺少 gzip"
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
  log "已安装 ${version}"

  systemctl restart "${SERVICE_NAME}"
  rm -f "${REQUEST_PATH}"
}

install -d -m 0750 -o "${AGENT_USER}" -g "${AGENT_GROUP}" "${UPGRADE_DIR}"
if ! mkdir "${LOCK_DIR}" 2>/dev/null; then
  log "已有升级辅助脚本正在执行"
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
Description=执行主机 Agent 升级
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
Description=监听主机 Agent 升级请求

[Path]
PathChanged=${UPGRADE_REQUEST_PATH}
Unit=${UPGRADE_SERVICE_NAME}.service

[Install]
WantedBy=multi-user.target
EOF_UPGRADE_PATH

  write_file "${UPGRADE_TIMER_FILE}" 0644 root:root <<EOF_UPGRADE_TIMER
[Unit]
Description=轮询主机 Agent 升级请求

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
    ""|skip|不修改|跳过|跳過|保持|默认|默認)
      printf 'skip\n'
      ;;
    off|none|no|disable|disabled|0|关闭|關閉|停用|禁用)
      printf 'off\n'
      ;;
    daily|day|1|1d|每天|每日|一天|1天)
      printf '1\n'
      ;;
    3|3d|3天|三天|三日|每三天)
      printf '3\n'
      ;;
    7|7d|weekly|7天|七天|七日|每七天|每周|每週)
      printf '7\n'
      ;;
    *)
      fail "Incus 自动重启周期无效：${raw}；可选 不修改、关闭、每天、3天、7天"
      ;;
  esac
}

validate_hhmm() {
  local value="$1"
  [[ "${value}" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || fail "北京时间格式无效：${value}；请使用 HH:MM，例如 04:00"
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
  log "重启周期无效：${INTERVAL_DAYS}"
  exit 1
fi
if [ -n "${TARGET_BEIJING_TIME}" ]; then
  if ! [[ "${TARGET_BEIJING_TIME}" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
    log "北京时间格式无效：${TARGET_BEIJING_TIME}"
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
  log "跳过 Incus 重启；距离上次重启 ${elapsed}s，周期 ${interval_seconds}s"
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
  log "重启 ${restart_unit}"
  systemctl restart "${restart_unit}"
elif command -v service >/dev/null 2>&1 && service incus status >/dev/null 2>&1; then
  log "通过 service 重启 incus"
  service incus restart
elif command -v service >/dev/null 2>&1 && service lxd status >/dev/null 2>&1; then
  log "通过 service 重启 lxd"
  service lxd restart
else
  log "未找到 Incus/LXD 服务"
  exit 1
fi

if command -v incus >/dev/null 2>&1; then
  incus admin waitready --timeout 60 >/dev/null 2>&1 || log "Incus 就绪等待超时"
fi

date +%s > "${LAST_RUN_PATH}"
chmod 0640 "${LAST_RUN_PATH}" 2>/dev/null || true
log "Incus 重启完成"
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
    log "未修改 Incus 自动重启配置"
    return 0
  fi
  if [ "${normalized_mode}" = "off" ]; then
    rm -f "${INCUS_RESTART_CRON}"
    log "已关闭 Incus 自动重启"
    return 0
  fi

  interval_days="${normalized_mode}"
  if [ -z "${INCUS_RESTART_BEIJING_TIME}" ]; then
    if [ "${ASSUME_YES}" -eq 1 ]; then
      fail "设置 Incus 自动重启时必须同时填写 --beijing-time，例如 --beijing-time 04:00"
    fi
    read -r -p "请输入 Incus 自动重启的北京时间 [默认 04:00]: " INCUS_RESTART_BEIJING_TIME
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
# 由 IncusHlii Agent 轻量修复脚本管理。
# 北京时间: ${INCUS_RESTART_BEIJING_TIME}
# 宿主机时区: ${local_timezone}
# 生成时对应的宿主机本地时间: ${local_description}
# cron 每小时在对应分钟唤醒一次；helper 仅在当前北京时间等于配置时间时执行重启。
${minute} * * * * root INCUSHLII_INCUS_RESTART_INTERVAL_DAYS=${interval_days} INCUSHLII_INCUS_RESTART_BEIJING_TIME=${INCUS_RESTART_BEIJING_TIME} INCUSHLII_AGENT_STATE_DIR=${STATE_DIR} INCUSHLII_AGENT_LOG_DIR=${LOG_DIR} ${INCUS_RESTART_HELPER}
EOF_CRON

  if systemctl list-unit-files cron.service --no-legend 2>/dev/null | grep -q '^cron.service'; then
    systemctl enable --now cron.service >/dev/null 2>&1 || true
  elif systemctl list-unit-files crond.service --no-legend 2>/dev/null | grep -q '^crond.service'; then
    systemctl enable --now crond.service >/dev/null 2>&1 || true
  fi

  log "已设置 Incus 自动重启：每 ${interval_days} 天一次，北京时间 ${INCUS_RESTART_BEIJING_TIME}，宿主机时区 ${local_timezone}，cron 分钟 ${minute}"
}

prompt_incus_restart() {
  if [ -n "${INCUS_RESTART_MODE}" ] || [ "${ASSUME_YES}" -eq 1 ] || [ ! -t 0 ]; then
    INCUS_RESTART_MODE="${INCUS_RESTART_MODE:-skip}"
    return 0
  fi

  cat <<'EOF_PROMPT'
是否配置 Incus 自动重启？
  说明：这是可选项，用于定期重启 Incus/LXD 服务，缓解部分节点长期运行后的 Incus 异常高占用。
  时间：请按北京时间填写，脚本会读取宿主机时区，并在 cron 中按北京时间判断是否执行。
  提醒：选择“不修改”时，只更新 Agent 相关配置，不新增、修改或删除 Incus 自动重启。

  不修改  不修改当前 Incus 自动重启配置
  关闭    关闭已有的 Incus 自动重启
  每天    每天重启一次
  3天     每 3 天重启一次
  7天     每 7 天重启一次
EOF_PROMPT
  read -r -p "请选择 [不修改/每天/3天/7天/关闭，默认 不修改]: " INCUS_RESTART_MODE
  INCUS_RESTART_MODE="${INCUS_RESTART_MODE:-不修改}"
}

repair_agent() {
  [ -f "${CONFIG_FILE}" ] || log "警告：未找到 Agent 配置文件：${CONFIG_FILE}"
  [ -x "${BIN_PATH}" ] || log "警告：未找到可执行 Agent 二进制：${BIN_PATH}"

  ensure_dirs
  write_upgrade_helper
  write_agent_dropins
  write_upgrade_units

  systemctl daemon-reload
  systemctl enable --now "${UPGRADE_SERVICE_NAME}.path" >/dev/null 2>&1 || true
  systemctl enable --now "${UPGRADE_SERVICE_NAME}.timer" >/dev/null 2>&1 || true
  systemctl restart "${SERVICE_NAME}.service"

  log "已修复 Agent 辅助脚本、systemd 保护配置和升级服务"
}

main() {
  parse_args "$@"
  require_root
  print_repair_notice
  prompt_incus_restart
  repair_agent
  configure_incus_restart_cron
  log "完成"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
