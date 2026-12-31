#!/bin/bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${ROOT_DIR}/platform.sh"
RUNNER_TARGET_HELPER_PATH="${RUNNER_TARGET_HELPER_PATH:-${ROOT_DIR}/runner-target.sh}"
REGISTRY_PATH="${RUNNER_REGISTRY_PATH:-${ROOT_DIR}/runners.tsv}"
DEFAULT_URL="${RUNNER_DEFAULT_URL:-}"
ARCHIVE_PATH="${RUNNER_ARCHIVE_PATH:-${ROOT_DIR}/${RUNNER_ARCHIVE_BASENAME}}"
IMAGE_DIR="${RUNNER_IMAGE_DIR:-${ARCHIVE_PATH%.tar.gz}.image}"
OVERLAY_DIR="${RUNNER_OVERLAY_DIR:-${ROOT_DIR}/overlay}"
PROVISION_SCRIPT_PATH="${RUNNER_PROVISION_SCRIPT_PATH:-${ROOT_DIR}/provision-runner-tooling.sh}"
SELF_NAME="$(basename "${0}")"
RUNNER_PGREP_BIN="${RUNNER_PGREP_BIN:-pgrep}"
RUNNER_PKILL_BIN="${RUNNER_PKILL_BIN:-pkill}"
RUNNER_SUDO_BIN="${RUNNER_SUDO_BIN:-sudo}"
RUNNER_LAUNCHD_HELPER="${RUNNER_LAUNCHD_HELPER:-/usr/local/libexec/actions-runner-fleet/launchd-helper}"
RUNNER_LAUNCHD_BOOT_PLIST_PATH="${RUNNER_LAUNCHD_BOOT_PLIST_PATH:-/Library/LaunchDaemons/com.github.actions-runner-fleet.user-agents.$(id -un).plist}"
RUNNER_STOP_GRACE_SECONDS="${RUNNER_STOP_GRACE_SECONDS:-2}"
RUNNER_LABELS="${RUNNER_LABELS:-}"
RUNNER_NO_DEFAULT_LABELS="${RUNNER_NO_DEFAULT_LABELS:-0}"

validate_service_path() {
  case "$1" in
    *[!a-zA-Z0-9_./:@+-]*) echo "Unsupported service path: use simple paths without whitespace or shell/XML special characters" >&2; exit 1 ;;
  esac
}
validate_service_path "${ROOT_DIR}"

detect_available_cpu_count() {
  local cpu_count=""
  local nproc_bin="${RUNNER_NPROC_BIN:-nproc}"
  local getconf_bin="${RUNNER_GETCONF_BIN:-getconf}"
  local sysctl_bin="${RUNNER_SYSCTL_BIN:-sysctl}"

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
      cpu_count=""
      ;;
  esac

  if [ -z "${cpu_count}" ] && command -v "${sysctl_bin}" >/dev/null 2>&1; then
    cpu_count="$("${sysctl_bin}" -n hw.ncpu 2>/dev/null || true)"
    cpu_count="${cpu_count//[[:space:]]/}"
  fi

  case "${cpu_count}" in
    ''|*[!0-9]*|0)
      echo "could not determine the number of available logical CPUs" >&2
      return 1
      ;;
  esac

  printf '%s\n' "${cpu_count}"
}

usage() {
  cat <<EOF
Usage:
  ./${SELF_NAME} help
  ./${SELF_NAME} list
  ./${SELF_NAME} track <name> <runner_dir>
  ./${SELF_NAME} reconcile <name>
  ./${SELF_NAME} reconcile-all
  ./${SELF_NAME} prepare-autoscale <name> <target_url>
  ./${SELF_NAME} register <name> <token> <target_url> [runner_dir]
  ./${SELF_NAME} install-service <name>
  ./${SELF_NAME} start <name>
  ./${SELF_NAME} stop <name>
  ./${SELF_NAME} status <name>
  ./${SELF_NAME} set-cpu-limit <name> <percent>
  ./${SELF_NAME} set-launchd-domain <system|user>

Notes:
  - ./config.sh is only needed once per new runner directory.
  - After a runner is configured, use ./run.sh or ./svc.sh to start it.
  - Each runner must live in its own directory and have its own name.
  - New runners default to ${ROOT_DIR}/.runners/<runner-name>.
  - Set RUNNER_DEFER_RECONCILE=1 to register quickly and provision later.
  - Set RUNNER_REPLACE_EXISTING=1 to replace a GitHub runner with the same name.
  - Target URLs may identify a repository (OWNER/REPOSITORY), organization
    (ORGANIZATION), or enterprise (enterprises/ENTERPRISE) under github.com.
  - Runner CPU limits are whole-number percentages; 100% equals one CPU,
    and the maximum matches the logical CPUs available to this process.
  - RUNNER_LABELS adds comma-separated custom labels during registration.
  - RUNNER_NO_DEFAULT_LABELS=1 makes jobs require a custom runner label.
  - set-launchd-domain (macOS) moves every runner between root LaunchDaemons
    (system) and agents in the account's own launchd domain (user), which
    codesign needs for job keychains. It restarts each runner in turn, so run
    it while they are idle.
  - The registry lives at: ${REGISTRY_PATH}
EOF
}

if [ ! -r "${RUNNER_TARGET_HELPER_PATH}" ]; then
  echo "runner target helper is missing: ${RUNNER_TARGET_HELPER_PATH}" >&2
  exit 1
fi
# shellcheck source=runner-target.sh
source "${RUNNER_TARGET_HELPER_PATH}"

ensure_registry() {
  touch "${REGISTRY_PATH}"
}

tracked_runner_rows() {
  ensure_registry
  awk -F '\t' 'NF >= 2 && $1 != "" && $2 != "" { print $1 "\t" $2 }' "${REGISTRY_PATH}"
}

runner_dir_for_name() {
  local name="$1"
  awk -F '\t' -v runner_name="${name}" '$1 == runner_name { print $2; exit }' "${REGISTRY_PATH}"
}

require_runner_dir() {
  local name="$1"
  local runner_dir

  ensure_registry
  runner_dir="$(runner_dir_for_name "${name}")"

  if [ -z "${runner_dir}" ]; then
    echo "runner '${name}' is not tracked in ${REGISTRY_PATH}" >&2
    exit 1
  fi

  if [ ! -d "${runner_dir}" ]; then
    echo "tracked directory does not exist: ${runner_dir}" >&2
    exit 1
  fi

  printf '%s\n' "${runner_dir}"
}

track_runner() {
  local name="$1"
  local runner_dir="$2"

  ensure_registry

  if [ -n "$(runner_dir_for_name "${name}")" ]; then
    echo "runner '${name}' is already tracked" >&2
    exit 1
  fi

  printf '%s\t%s\n' "${name}" "${runner_dir}" >> "${REGISTRY_PATH}"
  echo "tracked ${name} -> ${runner_dir}"
}

list_runners() {
  ensure_registry

  if [ ! -s "${REGISTRY_PATH}" ]; then
    echo "no runners tracked"
    exit 0
  fi

  awk -F '\t' 'BEGIN { printf "%-24s %s\n", "NAME", "DIRECTORY" } { printf "%-24s %s\n", $1, $2 }' "${REGISTRY_PATH}"
}

default_runner_dir() {
  local name="$1"
  local sanitized_name

  sanitized_name="$(printf '%s' "${name}" | tr -cs 'A-Za-z0-9._-' '-')"
  sanitized_name="${sanitized_name#-}"
  sanitized_name="${sanitized_name%-}"
  printf '%s\n' "${ROOT_DIR}/.runners/${sanitized_name}"
}

require_overlay() {
  local overlay_file

  if [ "${RUNNER_SERVICE_MANAGER}" = "systemd-user" ] && [ ! -f "${OVERLAY_DIR}/save-cpu-quota.mjs" ]; then
    echo "managed runner overlay file is missing: ${OVERLAY_DIR}/save-cpu-quota.mjs" >&2
    exit 1
  fi

  for overlay_file in \
    "${OVERLAY_DIR}/env.sh" \
    "${OVERLAY_DIR}/runsvc.sh" \
    "${OVERLAY_DIR}/runner-job-temp.sh" \
    "${OVERLAY_DIR}/svc.sh"; do
    if [ ! -f "${overlay_file}" ]; then
      echo "managed runner overlay file is missing: ${overlay_file}" >&2
      exit 1
    fi
  done
}

# Kit files replace whatever is at the destination, a symlink included; cp alone
# would write through a link planted by runner files and land outside the slot.
install_kit_file() {
  rm -f "$2"
  cp "$1" "$2"
}

# Print the directory that kit files for bin/ go into. A persistent runner's
# self-update leaves bin as a link to a sibling bin.<version> directory; that
# is the only link accepted, so kit files never land outside the runner.
resolve_kit_bin_dir() {
  local runner_dir="$1" link target_name target_parent physical_runner_dir

  if [ ! -L "${runner_dir}/bin" ]; then
    printf '%s\n' "${runner_dir}/bin"
    return 0
  fi

  link="$(readlink "${runner_dir}/bin")"
  case "${link}" in
    /*) ;;
    *) link="${runner_dir}/${link}" ;;
  esac
  target_name="${link##*/}"
  target_parent="${link%/*}"
  # Callers may test this in a condition, where errexit is off: fail explicitly.
  physical_runner_dir="$(cd -P "${runner_dir}" && pwd)" || return 1
  [ -n "${physical_runner_dir}" ] || return 1
  if [[ "${target_name}" =~ ^bin\.[0-9]+(\.[0-9]+)*$ ]] &&
     [ -d "${link}" ] && [ ! -L "${link}" ] &&
     [ "$(cd -P "${target_parent}" 2>/dev/null && pwd)" = "${physical_runner_dir}" ]; then
    printf '%s\n' "${runner_dir}/${target_name}"
    return 0
  fi

  echo "refusing to install kit files through bin/ in ${runner_dir}: it links to ${link}, not a bin.<version> directory in the runner" >&2
  return 1
}

# Everything copy_overlay refuses, checked without changing anything so callers
# can verify a runner before stopping it.
check_overlay_destinations() {
  local runner_dir="$1"

  validate_service_path "${runner_dir}"
  require_overlay
  if [ -L "${runner_dir}/job-hooks" ]; then
    echo "refusing to install kit files through a symlinked job-hooks/ in ${runner_dir}" >&2
    return 1
  fi
  resolve_kit_bin_dir "${runner_dir}" >/dev/null
}

copy_overlay() {
  local runner_dir="$1" kit_bin_dir

  check_overlay_destinations "${runner_dir}"
  kit_bin_dir="$(resolve_kit_bin_dir "${runner_dir}")"
  mkdir -p "${kit_bin_dir}" "${runner_dir}/job-hooks"
  rm -f "${runner_dir}/.kit-root"
  printf '%s\n' "${ROOT_DIR}" > "${runner_dir}/.kit-root"
  install_kit_file "${OVERLAY_DIR}/env.sh" "${runner_dir}/env.sh"
  if [ "${RUNNER_SERVICE_MANAGER}" = "systemd-user" ]; then
    install_kit_file "${OVERLAY_DIR}/save-cpu-quota.mjs" "${runner_dir}/.kit-save-cpu-quota.mjs"
    install_kit_file "${OVERLAY_DIR}/svc-systemd-user.sh" "${runner_dir}/svc.sh"
  else
    install_kit_file "${OVERLAY_DIR}/svc.sh" "${runner_dir}/svc.sh"
  fi
  install_kit_file "${OVERLAY_DIR}/runsvc.sh" "${kit_bin_dir}/runsvc.sh"
  install_kit_file "${OVERLAY_DIR}/autoscale-lock.mjs" "${kit_bin_dir}/autoscale-lock.mjs"
  install_kit_file "${OVERLAY_DIR}/autoscale-worker.mjs" "${kit_bin_dir}/autoscale-worker.mjs"
  install_kit_file "${OVERLAY_DIR}/runner-job-temp.sh" "${runner_dir}/job-hooks/runner-job-started.sh"
  install_kit_file "${OVERLAY_DIR}/runner-job-temp.sh" "${runner_dir}/job-hooks/runner-job-completed.sh"
  chmod u+x "${runner_dir}/job-hooks/runner-job-started.sh" "${runner_dir}/job-hooks/runner-job-completed.sh"
  install_kit_file "${OVERLAY_DIR}/bin/actions.runner.plist.template" "${kit_bin_dir}/actions.runner.plist.template"
  install_kit_file "${OVERLAY_DIR}/bin/actions.runner.agent.plist.template" "${kit_bin_dir}/actions.runner.agent.plist.template"
  install_kit_file "${OVERLAY_DIR}/bin/actions.runner.service.template" "${kit_bin_dir}/actions.runner.service.template"
  chmod u+x "${runner_dir}/env.sh" "${runner_dir}/svc.sh" "${kit_bin_dir}/runsvc.sh"
}

ensure_runtime_roots() {
  local runner_dir="$1"

  mkdir -p \
    "${runner_dir}/home/Library/Logs" \
    "${runner_dir}/home/.local/state" \
    "${runner_dir}/tmp" \
    "${runner_dir}/_work/_temp" \
    "${runner_dir}/tools"
}

provision_runner_tooling() {
  local runner_dir="$1"

  if [ ! -x "${PROVISION_SCRIPT_PATH}" ]; then
    echo "provisioning script is not executable: ${PROVISION_SCRIPT_PATH}" >&2
    exit 1
  fi

  "${PROVISION_SCRIPT_PATH}" --root "${runner_dir}"
}

reconcile_runner_dir() {
  local runner_dir="$1"

  if [ ! -d "${runner_dir}" ]; then
    echo "tracked directory does not exist: ${runner_dir}" >&2
    exit 1
  fi

  if [ ! -f "${runner_dir}/.runner" ] && [ ! -f "${runner_dir}/.autoscale-slot.json" ]; then
    echo "runner metadata not found in ${runner_dir}/.runner" >&2
    exit 1
  fi

  copy_overlay "${runner_dir}"
  ensure_runtime_roots "${runner_dir}"
  provision_runner_tooling "${runner_dir}"

  (
    cd "${runner_dir}"
    ./svc.sh install
  )

  echo "reconciled ${runner_dir}"
}

reconcile_runner_name() {
  local name="$1"
  local runner_dir

  runner_dir="$(require_runner_dir "${name}")"
  reconcile_runner_dir "${runner_dir}"
}

wait_for_runner_start() {
  local runner_dir="$1"
  local attempt
  local status_output

  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    status_output="$(
      cd "${runner_dir}" && ./svc.sh status 2>&1 || true
    )"

    if printf '%s\n' "${status_output}" | grep -q "Started:"; then
      return 0
    fi

    sleep 1
  done

  echo "runner did not report started status after reconcile: ${runner_dir}" >&2
  exit 1
}

runner_path_regex() {
  printf '%s' "$1" | sed -e 's/[][(){}.^$*+?|\\]/\\&/g'
}

runner_process_pids() {
  local runner_dir="$1"
  local escaped_runner_dir

  escaped_runner_dir="$(runner_path_regex "${runner_dir}")"

  {
    "${RUNNER_PGREP_BIN}" -f "${escaped_runner_dir}/runsvc\\.sh" 2>/dev/null || true
    "${RUNNER_PGREP_BIN}" -f "${escaped_runner_dir}/bin/Runner\\.Listener" 2>/dev/null || true
    "${RUNNER_PGREP_BIN}" -f "${escaped_runner_dir}/bin\\.[^/]+/Runner\\.Worker" 2>/dev/null || true
  } | awk 'NF > 0 { print $1 }' | sort -u
}

kill_runner_processes() {
  local runner_dir="$1"
  local signal="$2"
  local escaped_runner_dir

  escaped_runner_dir="$(runner_path_regex "${runner_dir}")"

  "${RUNNER_PKILL_BIN}" -"${signal}" -f "${escaped_runner_dir}/runsvc\\.sh" 2>/dev/null || true
  "${RUNNER_PKILL_BIN}" -"${signal}" -f "${escaped_runner_dir}/bin/Runner\\.Listener" 2>/dev/null || true
  "${RUNNER_PKILL_BIN}" -"${signal}" -f "${escaped_runner_dir}/bin\\.[^/]+/Runner\\.Worker" 2>/dev/null || true
}

ensure_runner_stopped() {
  local runner_dir="$1"
  local pids

  pids="$(runner_process_pids "${runner_dir}")"
  if [ -z "${pids}" ]; then
    return 0
  fi

  echo "detected lingering runner processes in ${runner_dir}; sending SIGTERM"
  kill_runner_processes "${runner_dir}" TERM
  sleep "${RUNNER_STOP_GRACE_SECONDS}"

  pids="$(runner_process_pids "${runner_dir}")"
  if [ -z "${pids}" ]; then
    echo "runner processes terminated for ${runner_dir}"
    return 0
  fi

  echo "runner processes still alive in ${runner_dir}; sending SIGKILL"
  kill_runner_processes "${runner_dir}" KILL
  sleep 1

  pids="$(runner_process_pids "${runner_dir}")"
  if [ -n "${pids}" ]; then
    echo "failed to stop all runner processes in ${runner_dir}; remaining PIDs: ${pids//$'\n'/ }" >&2
    exit 1
  fi

  echo "runner processes terminated for ${runner_dir}"
}

reconcile_all_runners() {
  local runner_name
  local runner_dir
  local failed_runners=()

  if [ "${RUNNER_SERVICE_MANAGER}" = "launchd" ] &&
     [ "${RUNNER_LAUNCHD_TEST_SKIP_ROOT:-0}" != "1" ] &&
     [ "$(id -u)" -ne 0 ]; then
    if [ -x "${RUNNER_LAUNCHD_HELPER}" ]; then
      "${RUNNER_SUDO_BIN}" "${RUNNER_LAUNCHD_HELPER}" check || {
        echo "launchd helper access failed; rerun sudo ./install-launchd-helper.sh" >&2
        exit 1
      }
    else
      "${RUNNER_SUDO_BIN}" -v || {
        echo "macOS administrator access is required to install system LaunchDaemons" >&2
        exit 1
      }
    fi
  fi

  while IFS=$'\t' read -r runner_name runner_dir; do
    [ -n "${runner_name}" ] || continue
    [ -n "${runner_dir}" ] || continue

    echo "rolling reconcile for ${runner_name}"
    # Refuse before stopping: a runner the kit cannot update keeps running.
    if ! (check_overlay_destinations "${runner_dir}"); then
      echo "skipped ${runner_name}; it was not stopped" >&2
      failed_runners+=("${runner_name}")
      continue
    fi
    if [ -x "${runner_dir}/svc.sh" ]; then
      (
        cd "${runner_dir}"
        ./svc.sh stop || true
      )
      ensure_runner_stopped "${runner_dir}"
    fi
    # A separate process keeps errexit in force inside the reconcile; a failure
    # still restarts the runner on whatever files it has rather than leaving it down.
    if ! "${ROOT_DIR}/manage-runners.sh" reconcile "${runner_name}" </dev/null; then
      echo "reconcile failed for ${runner_name}; restarting it" >&2
      failed_runners+=("${runner_name}")
    fi
    if ! (cd "${runner_dir}" && ./svc.sh start) ||
       ! (wait_for_runner_start "${runner_dir}"); then
      echo "${runner_name} did not start; check ./manage-runners.sh status ${runner_name}" >&2
      failed_runners+=("${runner_name}")
    fi
  done < <(tracked_runner_rows)

  if [ "${#failed_runners[@]}" -gt 0 ]; then
    echo "reconcile-all finished with problems: $(printf '%s\n' "${failed_runners[@]}" | sort -u | tr '\n' ' ')" >&2
    exit 1
  fi
}

# Extract the runner archive once per archive; new runner directories are
# copy-on-write clones of the image (reflink on XFS/Btrfs, clonefile on APFS),
# so the runner binaries occupy disk space only once per host.
ensure_runner_image() {
  local staging_dir

  if [ -d "${IMAGE_DIR}" ]; then
    return 0
  fi

  staging_dir="$(mktemp -d "$(dirname "${IMAGE_DIR}")/.runner-image.XXXXXX")"
  tar -xzf "${ARCHIVE_PATH}" -C "${staging_dir}"

  if [ -d "${IMAGE_DIR}" ]; then
    rm -rf "${staging_dir}"
  else
    mv "${staging_dir}" "${IMAGE_DIR}"
  fi
}

clone_runner_image() {
  local runner_dir="$1"

  mkdir -p "${runner_dir}"
  if cp -a --reflink=auto "${IMAGE_DIR}/." "${runner_dir}/" 2>/dev/null; then
    return 0
  fi
  if cp -c -Rp "${IMAGE_DIR}/." "${runner_dir}/" 2>/dev/null; then
    return 0
  fi
  cp -Rp "${IMAGE_DIR}/." "${runner_dir}/"
}

# Provision a new, unregistered slot. Never convert or replace an existing runner.
prepare_autoscale_slot() {
  local name="$1" url="$2" runner_dir
  [[ "${name}" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || { echo "invalid slot name" >&2; exit 1; }
  local scope
  scope="$(github_runner_scope_from_url "${url}")"
  [ "${scope}" != "enterprise" ] || { echo "autoscaling does not support enterprise scope" >&2; exit 1; }
  ensure_registry
  [ -z "$(runner_dir_for_name "${name}")" ] || { echo "slot name is already tracked" >&2; exit 1; }
  runner_dir="$(default_runner_dir "${name}")"
  [ ! -e "${runner_dir}" ] || { echo "slot directory already exists" >&2; exit 1; }
  validate_service_path "${runner_dir}"
  ensure_runner_image
  clone_runner_image "${runner_dir}"
  chmod 700 "${runner_dir}"
  (umask 077; printf '{"agentName":"%s","gitHubUrl":"%s","version":1}\n' "${name}" "${url}" > "${runner_dir}/.autoscale-slot.json")
  track_runner "${name}" "${runner_dir}"
  reconcile_runner_dir "${runner_dir}"
  touch "${runner_dir}/.autoscale-prepared"
}

register_runner() {
  local name="$1"
  local token="$2"
  local url="${3:-${DEFAULT_URL}}"
  local runner_dir="${4:-$(default_runner_dir "${name}")}"
  validate_service_path "${runner_dir}"

  case "${RUNNER_NO_DEFAULT_LABELS}" in
    0) ;;
    1)
      [ -n "${RUNNER_LABELS}" ] || {
        echo "RUNNER_LABELS is required when RUNNER_NO_DEFAULT_LABELS=1" >&2
        exit 1
      }
      ;;
    *)
      echo "RUNNER_NO_DEFAULT_LABELS must be 0 or 1" >&2
      exit 1
      ;;
  esac

  ensure_registry
  [ -n "${url}" ] || {
    echo "GitHub repository, organization, or enterprise URL is required" >&2
    exit 1
  }
  if ! github_runner_scope_from_url "${url}" >/dev/null; then
    echo "GitHub target must be a repository, organization, or enterprise URL under https://github.com/" >&2
    exit 1
  fi

  if [ -n "$(runner_dir_for_name "${name}")" ]; then
    echo "runner '${name}' is already tracked" >&2
    exit 1
  fi

  if [ ! -f "${ARCHIVE_PATH}" ]; then
    echo "runner archive not found: ${ARCHIVE_PATH}" >&2
    exit 1
  fi

  if [ -e "${runner_dir}" ] && [ -n "$(ls -A "${runner_dir}" 2>/dev/null)" ]; then
    echo "target directory is not empty: ${runner_dir}" >&2
    exit 1
  fi

  validate_service_path "${runner_dir}"
  ensure_runner_image
  clone_runner_image "${runner_dir}"

  (
    cd "${runner_dir}"
    config_args=(
      ./config.sh
      --unattended
      --url "${url}"
      --token "${token}"
      --name "${name}"
      --work "_work"
    )
    if [ "${RUNNER_REPLACE_EXISTING:-0}" = "1" ]; then
      config_args+=(--replace)
    fi
    if [ "${RUNNER_NO_DEFAULT_LABELS}" = "1" ]; then
      config_args+=(--no-default-labels)
    fi
    if [ -n "${RUNNER_LABELS}" ]; then
      config_args+=(--labels "${RUNNER_LABELS}")
    fi
    "${config_args[@]}"
  )

  track_runner "${name}" "${runner_dir}"

  if [ "${RUNNER_DEFER_RECONCILE:-0}" = "1" ]; then
    echo "registered ${name}; provisioning deferred"
    return 0
  fi

  reconcile_runner_dir "${runner_dir}"
}

run_service_command() {
  local name="$1"
  local service_command="$2"
  local should_reconcile="${3:-0}"
  local runner_dir

  runner_dir="$(require_runner_dir "${name}")"
  if [ "${should_reconcile}" -eq 1 ]; then
    reconcile_runner_dir "${runner_dir}"
  fi

  (
    cd "${runner_dir}"
    ./svc.sh "${service_command}"
  )

  if [ "${service_command}" = "stop" ]; then
    ensure_runner_stopped "${runner_dir}"
  fi
}

set_runner_cpu_limit() {
  local name="$1"
  local cpu_quota_percent="$2"
  local runner_dir
  local quota_path node_bin
  local available_cpu_count
  local max_cpu_quota_percent

  case "${cpu_quota_percent}" in
    ''|*[!0-9]*)
      echo "CPU quota must be a whole-number percent (received '${cpu_quota_percent}')" >&2
      exit 1
      ;;
  esac
  available_cpu_count="$(detect_available_cpu_count)"
  max_cpu_quota_percent="$((available_cpu_count * 100))"
  if [ "${cpu_quota_percent}" -lt 1 ] || [ "${cpu_quota_percent}" -gt "${max_cpu_quota_percent}" ]; then
    echo "CPU quota must be between 1% and ${max_cpu_quota_percent}% (${available_cpu_count} logical CPUs available)" >&2
    exit 1
  fi

  runner_dir="$(require_runner_dir "${name}")"
  quota_path="${runner_dir}/.cpu-quota"

  if [ -x "${runner_dir}/svc.sh" ] && grep -q 'set-cpu-limit)' "${runner_dir}/svc.sh"; then
    (
      cd "${runner_dir}"
      ./svc.sh set-cpu-limit "${cpu_quota_percent}"
    )
    return 0
  fi

  if [ "${RUNNER_SERVICE_MANAGER}" = "systemd-user" ]; then
    node_bin="${ROOT_DIR}/host-tools/node24/bin/node"
    [ -x "${node_bin}" ] || node_bin=node
    "${RUNNERCTL_NODE_BIN:-${node_bin}}" "${OVERLAY_DIR}/save-cpu-quota.mjs" "${runner_dir}" "${cpu_quota_percent}"
  else
    printf '%s\n' "${cpu_quota_percent}" > "${quota_path}.tmp"
    mv "${quota_path}.tmp" "${quota_path}"
  fi
  echo "CPU limit for ${name}: ${cpu_quota_percent}% (applies when the managed service is installed)"
}

set_launchd_domain() {
  local mode="$1"

  case "${mode}" in
    system|user) ;;
    *) usage; exit 1 ;;
  esac
  if [ "${RUNNER_SERVICE_MANAGER}" != "launchd" ]; then
    echo "launchd domains apply only to macOS runners" >&2
    exit 1
  fi
  if [ "${mode}" = "user" ] && [ ! -f "${RUNNER_LAUNCHD_BOOT_PLIST_PATH}" ]; then
    echo "user-domain runners need the boot job that starts them without a login; run sudo ./install-launchd-helper.sh first" >&2
    exit 1
  fi

  printf '%s\n' "${mode}" > "${ROOT_DIR}/.launchd-domain.tmp"
  mv "${ROOT_DIR}/.launchd-domain.tmp" "${ROOT_DIR}/.launchd-domain"
  echo "runners now use the ${mode} launchd domain; restarting each runner"
  reconcile_all_runners
}

case "${1:-help}" in
  help|-h|--help)
    usage
    ;;
  list)
    list_runners
    ;;
  track)
    if [ "$#" -ne 3 ]; then
      usage
      exit 1
    fi
    track_runner "$2" "$3"
    ;;
  reconcile)
    if [ "$#" -ne 2 ]; then
      usage
      exit 1
    fi
    reconcile_runner_name "$2"
    ;;
  reconcile-all)
    if [ "$#" -ne 1 ]; then
      usage
      exit 1
    fi
    reconcile_all_runners
    ;;
  prepare-autoscale)
    [ "$#" -eq 3 ] || { usage; exit 1; }
    prepare_autoscale_slot "$2" "$3"
    ;;
  register)
    if [ "$#" -lt 3 ] || [ "$#" -gt 5 ]; then
      usage
      exit 1
    fi
    register_runner "$2" "$3" "${4:-}" "${5:-}"
    ;;
  install-service)
    if [ "$#" -ne 2 ]; then
      usage
      exit 1
    fi
    run_service_command "$2" install 1
    ;;
  start)
    if [ "$#" -ne 2 ]; then
      usage
      exit 1
    fi
    run_service_command "$2" start 1
    ;;
  stop)
    if [ "$#" -ne 2 ]; then
      usage
      exit 1
    fi
    run_service_command "$2" stop
    ;;
  status)
    if [ "$#" -ne 2 ]; then
      usage
      exit 1
    fi
    run_service_command "$2" status
    ;;
  set-cpu-limit)
    if [ "$#" -ne 3 ]; then
      usage
      exit 1
    fi
    set_runner_cpu_limit "$2" "$3"
    ;;
  set-launchd-domain)
    if [ "$#" -ne 2 ]; then
      usage
      exit 1
    fi
    set_launchd_domain "$2"
    ;;
  *)
    usage
    exit 1
    ;;
esac
