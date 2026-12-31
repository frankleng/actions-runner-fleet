#!/bin/bash

set -euo pipefail

RUNNER_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
case "${RUNNER_ROOT}" in
  *[!a-zA-Z0-9_./:@+-]*) echo "Unsupported service path: whitespace or shell/XML special characters" >&2; exit 1 ;;
esac
RUNNER_METADATA_PATH="${RUNNER_ROOT}/.runner"
# Slot identity survives the ephemeral runner's automatic deregistration.
if [ -f "${RUNNER_ROOT}/.autoscale-slot.json" ]; then
  RUNNER_METADATA_PATH="${RUNNER_ROOT}/.autoscale-slot.json"
fi
SVC_CMD="${1:-status}"
SYSTEMCTL_BIN="${RUNNER_SYSTEMCTL_BIN:-systemctl}"
LOGINCTL_BIN="${RUNNER_LOGINCTL_BIN:-loginctl}"
UNIT_DIR="${RUNNER_SYSTEMD_USER_DIR:-${HOME}/.config/systemd/user}"

read_runner_json_value() {
  awk -F '"' -v field_name="$1" '
    NR == 1 { sub(/^\xef\xbb\xbf/, "") }
    { for (i = 2; i <= NF; i += 2) if ($i == field_name) { print $(i + 2); exit } }
  ' "${RUNNER_METADATA_PATH}"
}

[ -f "${RUNNER_METADATA_PATH}" ] || { echo "runner metadata missing: ${RUNNER_METADATA_PATH}" >&2; exit 1; }
RUNNER_NAME="$(read_runner_json_value agentName)"
GITHUB_URL="$(read_runner_json_value gitHubUrl)"
RUNNER_OWNER="${GITHUB_URL%/}"
RUNNER_OWNER="${RUNNER_OWNER##*/}"
# GitHub's runner self-update swaps bin/ for upstream files, whose service
# template uses placeholders this script does not fill and whose runsvc.sh lacks
# the kit's wrapper. Prefer the kit's own copies while the kit is on disk.
KIT_OVERLAY_DIR=""
if [ -f "${RUNNER_ROOT}/.kit-root" ]; then
  KIT_OVERLAY_DIR="$(cat "${RUNNER_ROOT}/.kit-root")/overlay"
fi

kit_or_runner_file() {
  if [ -n "${KIT_OVERLAY_DIR}" ] && [ -f "${KIT_OVERLAY_DIR}/$1" ]; then
    printf '%s\n' "${KIT_OVERLAY_DIR}/$1"
  else
    printf '%s\n' "${RUNNER_ROOT}/$2"
  fi
}

SVC_NAME="actions.runner.${RUNNER_OWNER}.${RUNNER_NAME// /_}"
UNIT_NAME="${SVC_NAME}.service"
UNIT_PATH="${UNIT_DIR}/${UNIT_NAME}"
TEMPLATE_PATH="$(kit_or_runner_file bin/actions.runner.service.template bin/actions.runner.service.template)"
RUNSVC_SOURCE_PATH="$(kit_or_runner_file runsvc.sh bin/runsvc.sh)"
CONFIG_PATH="${RUNNER_ROOT}/.service"
CPU_QUOTA_PATH="${RUNNER_ROOT}/.cpu-quota"

fail() {
  echo "Failed: $*" >&2
  exit 1
}

detect_available_cpu_count() {
  local cpu_count=""
  local nproc_bin="${RUNNER_NPROC_BIN:-nproc}"
  local getconf_bin="${RUNNER_GETCONF_BIN:-getconf}"

  if command -v "${nproc_bin}" >/dev/null 2>&1; then
    cpu_count="$("${nproc_bin}" 2>/dev/null || true)"
  fi
  cpu_count="${cpu_count//[[:space:]]/}"

  case "${cpu_count}" in
    ''|*[!0-9]*|0)
      cpu_count=""
      ;;
  esac

  if [ -z "${cpu_count}" ] && command -v "${getconf_bin}" >/dev/null 2>&1; then
    cpu_count="$("${getconf_bin}" _NPROCESSORS_ONLN 2>/dev/null || true)"
    cpu_count="${cpu_count//[[:space:]]/}"
  fi

  case "${cpu_count}" in
    ''|*[!0-9]*|0)
      fail "could not determine the number of available logical CPUs"
      ;;
  esac

  printf '%s\n' "${cpu_count}"
}

AVAILABLE_CPU_COUNT="$(detect_available_cpu_count)"
MAX_CPU_QUOTA_PERCENT="$((AVAILABLE_CPU_COUNT * 100))"
CALCULATED_DEFAULT_CPU_QUOTA_PERCENT="$((MAX_CPU_QUOTA_PERCENT * 50 / 100))"
DEFAULT_CPU_QUOTA_PERCENT="${RUNNER_DEFAULT_CPU_QUOTA_PERCENT:-${CALCULATED_DEFAULT_CPU_QUOTA_PERCENT}}"

validate_cpu_quota_percent() {
  local value="$1"

  case "${value}" in
    ''|*[!0-9]*)
      fail "CPU quota must be a whole-number percent (received '${value}')"
      ;;
  esac

  [ "${value}" -ge 1 ] || fail "CPU quota must be at least 1%"
  [ "${value}" -le "${MAX_CPU_QUOTA_PERCENT}" ] || \
    fail "CPU quota must not exceed ${MAX_CPU_QUOTA_PERCENT}% (${AVAILABLE_CPU_COUNT} logical CPUs available)"
}

read_cpu_quota_percent() {
  local value="${DEFAULT_CPU_QUOTA_PERCENT}"

  if [ -f "${CPU_QUOTA_PATH}" ]; then
    value="$(tr -d '[:space:]' < "${CPU_QUOTA_PATH}")"
  fi

  if [ "${value}" -gt "${MAX_CPU_QUOTA_PERCENT}" ] 2>/dev/null; then
    echo "Saved CPU quota exceeds current CPU capacity; using the host ceiling" >&2
    value="${MAX_CPU_QUOTA_PERCENT}"
  fi
  validate_cpu_quota_percent "${value}"
  printf '%s\n' "${value}"
}

persist_cpu_quota_percent() {
  local value="$1"
  local node_bin="${RUNNER_ROOT}/externals/node24/bin/node"

  validate_cpu_quota_percent "${value}"
  # Reapplying a drifted live limit usually needs no disk update or Node process.
  if [ -f "${CPU_QUOTA_PATH}" ] && [ ! -L "${CPU_QUOTA_PATH}" ] &&
     cmp -s "${CPU_QUOTA_PATH}" <(printf '%s\n' "${value}"); then
    return 0
  fi
  [ -x "${node_bin}" ] || node_bin=node
  "${node_bin}" "${RUNNER_ROOT}/.kit-save-cpu-quota.mjs" "${RUNNER_ROOT}" "${value}"
}

render_service_unit() {
  local cpu_quota_percent

  [ -f "${TEMPLATE_PATH}" ] || fail "service template missing: ${TEMPLATE_PATH}"
  case "${RUNNER_NAME}:${RUNNER_ROOT}" in
    *[!a-zA-Z0-9_./:@+-]*) fail "Unsupported service identity or path" ;;
  esac
  cpu_quota_percent="$(read_cpu_quota_percent)"
  mkdir -p "${UNIT_DIR}"
  sed \
    -e "s#{{RunnerName}}#${RUNNER_NAME}#g" \
    -e "s#{{RunnerRoot}}#${RUNNER_ROOT}#g" \
    -e "s#{{CPUQuotaPercent}}#${cpu_quota_percent}#g" \
    "${TEMPLATE_PATH}" > "${UNIT_PATH}.tmp"
  # A unit with leftover placeholders (for example User={{User}}) fails at
  # every boot with status 217/USER; keep the previous unit instead.
  if grep -q '{{' "${UNIT_PATH}.tmp"; then
    rm -f "${UNIT_PATH}.tmp"
    fail "service template ${TEMPLATE_PATH} left unrendered placeholders; run ./manage-runners.sh reconcile ${RUNNER_NAME}"
  fi
  mv "${UNIT_PATH}.tmp" "${UNIT_PATH}"
}

apply_live_cpu_quota() {
  local cpu_quota_percent="$1"

  if "${SYSTEMCTL_BIN}" --user is-active --quiet "${UNIT_NAME}"; then
    "${SYSTEMCTL_BIN}" --user set-property --runtime \
      "${UNIT_NAME}" "CPUQuota=${cpu_quota_percent}%"
  fi
}

# User units only start at boot when the account lingers; enable it so runners
# come back after a reboot without an interactive login.
ensure_linger() {
  local runner_user

  command -v "${LOGINCTL_BIN}" >/dev/null 2>&1 || return 0
  runner_user="$(id -un)"
  if [ "$("${LOGINCTL_BIN}" show-user "${runner_user}" --property=Linger --value 2>/dev/null)" = "yes" ]; then
    return 0
  fi

  if "${LOGINCTL_BIN}" enable-linger "${runner_user}" 2>/dev/null; then
    echo "enabled login lingering; runners will start at boot"
  else
    echo "warning: runners will not start at boot until lingering is enabled: sudo loginctl enable-linger ${runner_user}" >&2
  fi
}

install_runner_slice_defaults() {
  local drop_in_dir="${UNIT_DIR}/runners.slice.d"
  local temp_path

  mkdir -p "${drop_in_dir}"
  temp_path="$(mktemp "${drop_in_dir}/.fleet-memory.XXXXXX")"
  cat > "${temp_path}" <<'EOF'
[Slice]
MemoryHigh=65%
MemoryMax=90%
MemorySwapMax=2G
EOF
  chmod 0644 "${temp_path}"
  mv "${temp_path}" "${drop_in_dir}/10-fleet-memory.conf"
}

install_service() {
  ensure_linger
  (cd "${RUNNER_ROOT}" && ./env.sh)
  # Replace by rename: a running listener's bash reads runsvc.sh incrementally.
  # Never write through a leftover link at the temporary name.
  rm -f "${RUNNER_ROOT}/runsvc.sh.tmp"
  cp "${RUNSVC_SOURCE_PATH}" "${RUNNER_ROOT}/runsvc.sh.tmp"
  chmod u+x "${RUNNER_ROOT}/runsvc.sh.tmp"
  mv "${RUNNER_ROOT}/runsvc.sh.tmp" "${RUNNER_ROOT}/runsvc.sh"
  persist_cpu_quota_percent "$(read_cpu_quota_percent)"
  render_service_unit
  install_runner_slice_defaults
  printf '%s\n' "${UNIT_PATH}" > "${CONFIG_PATH}"
  "${SYSTEMCTL_BIN}" --user daemon-reload
  "${SYSTEMCTL_BIN}" --user enable "${UNIT_NAME}"
  apply_live_cpu_quota "$(read_cpu_quota_percent)"
  echo "svc install complete"
}

status_service() {
  echo "status ${SVC_NAME}:"
  echo
  echo "CPU limit: $(read_cpu_quota_percent)%"
  echo
  if [ ! -f "${UNIT_PATH}" ]; then echo "not installed"; echo; return 0; fi
  echo "${UNIT_PATH}"
  echo
  if "${SYSTEMCTL_BIN}" --user is-active --quiet "${UNIT_NAME}"; then
    pid="$("${SYSTEMCTL_BIN}" --user show -p MainPID --value "${UNIT_NAME}")"
    local control_group
    control_group="$("${SYSTEMCTL_BIN}" --user show -p ControlGroup --value "${UNIT_NAME}")"
    if [[ "${control_group}" == /* ]] && [ -r "/sys/fs/cgroup${control_group}/cpu.max" ]; then
      printf 'Live CPU quota: %s\n' "$(cat "/sys/fs/cgroup${control_group}/cpu.max")"
    fi
    echo "Started:"
    printf '%s 0 %s\n' "${pid}" "${SVC_NAME}"
  else
    echo "Stopped"
  fi
  echo
}

set_cpu_limit() {
  local cpu_quota_percent="${1:-}"

  validate_cpu_quota_percent "${cpu_quota_percent}"
  persist_cpu_quota_percent "${cpu_quota_percent}"

  if [ -f "${UNIT_PATH}" ]; then
    render_service_unit
    if [ "${2:-}" != "--defer-reload" ]; then
      "${SYSTEMCTL_BIN}" --user daemon-reload
    fi
    apply_live_cpu_quota "${cpu_quota_percent}"
  fi

  echo "CPU limit for ${RUNNER_NAME}: ${cpu_quota_percent}%"
}

case "${SVC_CMD}" in
  install) install_service ;;
  start) [ -f "${UNIT_PATH}" ] || install_service; "${SYSTEMCTL_BIN}" --user start "${UNIT_NAME}"; status_service ;;
  stop) "${SYSTEMCTL_BIN}" --user stop "${UNIT_NAME}" 2>/dev/null || true; status_service ;;
  status) status_service ;;
  set-cpu-limit) set_cpu_limit "${2:-}" "${3:-}" ;;
  uninstall) "${SYSTEMCTL_BIN}" --user disable --now "${UNIT_NAME}" 2>/dev/null || true; rm -f "${UNIT_PATH}" "${CONFIG_PATH}"; "${SYSTEMCTL_BIN}" --user daemon-reload ;;
  prune-logs)
    find "${RUNNER_ROOT}/_diag" -type f -mtime "+${RUNNER_LOG_RETENTION_DAYS:-7}" -delete 2>/dev/null || true
    ;;
  *) echo "Usage: ./svc.sh [install|start|stop|status|set-cpu-limit <percent>|uninstall|prune-logs]" >&2; exit 1 ;;
esac
