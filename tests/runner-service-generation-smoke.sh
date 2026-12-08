#!/bin/bash

set -euo pipefail
export RUNNER_LAUNCHD_TEST_SKIP_ROOT=1

if [ "$(uname -s)" != "Darwin" ]; then
  echo "skipping launchd service smoke test on non-macOS host"
  exit 0
fi

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OVERLAY_DIR="${ROOT_DIR}/overlay"

temp_dir="$(mktemp -d)"
temp_user_home="${temp_dir}/launchd-user"
launch_daemons_path="${temp_dir}/Library/LaunchDaemons"
runner_dir="${temp_dir}/runner"
launchctl_stub="${temp_dir}/launchctl"
pgrep_stub="${temp_dir}/pgrep"
pkill_stub="${temp_dir}/pkill"
pgrep_log="${temp_dir}/pgrep.log"
pkill_log="${temp_dir}/pkill.log"
process_state="${temp_dir}/process.state"
expected_default_cpu_quota="$(( $(sysctl -n hw.ncpu) * 50 ))"
trap 'rm -rf "${temp_dir}"' EXIT

mkdir -p "${runner_dir}/bin" "${runner_dir}/externals/node20/bin" "${temp_user_home}" "${launch_daemons_path}"
mkdir -p "${temp_dir}/host-tools/pnpm-tools/bin"
cat > "${temp_dir}/host-tools/pnpm-tools/bin/wrangler" <<'EOF'
#!/bin/sh
printf '4.69.0\n'
EOF
chmod u+x "${temp_dir}/host-tools/pnpm-tools/bin/wrangler"
runner_dir="$(cd "${runner_dir}" && pwd -P)"
temp_user_home="$(cd "${temp_user_home}" && pwd -P)"

cat > "${runner_dir}/.runner" <<'EOF'
{
  "agentName": "smoke-runner",
  "gitHubUrl": "https://github.com/example-org"
}
EOF

cp "${OVERLAY_DIR}/env.sh" "${runner_dir}/env.sh"
cp "${OVERLAY_DIR}/svc.sh" "${runner_dir}/svc.sh"
cp "${OVERLAY_DIR}/runsvc.sh" "${runner_dir}/bin/runsvc.sh"
cp "${OVERLAY_DIR}/bin/actions.runner.plist.template" "${runner_dir}/bin/actions.runner.plist.template"
cp "${OVERLAY_DIR}/bin/actions.runner.agent.plist.template" "${runner_dir}/bin/actions.runner.agent.plist.template"
chmod +x "${runner_dir}/env.sh" "${runner_dir}/svc.sh" "${runner_dir}/bin/runsvc.sh"

cat > "${runner_dir}/externals/node20/bin/node" <<'EOF'
#!/bin/bash
sleep 0.5
exit 0
EOF
chmod +x "${runner_dir}/externals/node20/bin/node"

cat > "${launchctl_stub}" <<'EOF'
#!/bin/bash
# Nothing is loaded.
[ "$1" != "print" ]
EOF
chmod +x "${launchctl_stub}"

cat > "${pgrep_stub}" <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> "${RUNNER_TEST_PGREP_LOG:?}"
if [ -s "${RUNNER_TEST_PROCESS_STATE:?}" ]; then
  cat "${RUNNER_TEST_PROCESS_STATE}"
fi
EOF
chmod +x "${pgrep_stub}"

cat > "${pkill_stub}" <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> "${RUNNER_TEST_PKILL_LOG:?}"
if [ -f "${RUNNER_TEST_PROCESS_STATE:?}" ]; then
  : > "${RUNNER_TEST_PROCESS_STATE}"
fi
EOF
chmod +x "${pkill_stub}"

(
  cd "${runner_dir}"
  RUNNER_PROVISION_SCRIPT_PATH="${ROOT_DIR}/provision-runner-tooling.sh" \
  RUNNER_HOST_TOOLS_DIR="${temp_dir}/host-tools" \
  RUNNER_PNPM_STORE_DIR="${temp_dir}/pnpm-store" \
  ./env.sh
  RUNNER_PROVISION_SCRIPT_PATH="${ROOT_DIR}/provision-runner-tooling.sh" \
  RUNNER_HOST_TOOLS_DIR="${temp_dir}/host-tools" \
  RUNNER_PNPM_STORE_DIR="${temp_dir}/pnpm-store" \
  RUNNER_LAUNCHD_USER_HOME="${temp_user_home}" \
  RUNNER_LAUNCH_PATH="${launch_daemons_path}" \
  RUNNER_LAUNCHCTL_BIN="${launchctl_stub}" \
  ./svc.sh install
)

plist_path="${launch_daemons_path}/actions.runner.example-org.smoke-runner.plist"

grep -q "<key>HOME</key>" "${plist_path}"
grep -q "<string>${runner_dir}/home</string>" "${plist_path}"
grep -q "<key>TMPDIR</key>" "${plist_path}"
grep -q "<string>${runner_dir}/tmp/managed-job</string>" "${plist_path}"
grep -q "${runner_dir}/home/Library/Logs/actions.runner.example-org.smoke-runner/stdout.log" "${plist_path}"
grep -q "${runner_dir}/home/Library/Logs/actions.runner.example-org.smoke-runner/stderr.log" "${plist_path}"
grep -q '<key>UserName</key>' "${plist_path}"
if grep -q '<key>ProcessType</key>' "${plist_path}"; then
  echo "system LaunchDaemon must not use the interactive process type"
  exit 1
fi
grep -q '\.env' "${runner_dir}/runsvc.sh"
grep -q '\.path' "${runner_dir}/runsvc.sh"
grep -q -- '--include-children' "${runner_dir}/runsvc.sh"
[ "$(cat "${runner_dir}/.cpu-quota")" = "${expected_default_cpu_quota}" ]

status_output="$(
  cd "${runner_dir}"
  RUNNER_LAUNCHD_USER_HOME="${temp_user_home}" \
  RUNNER_LAUNCH_PATH="${launch_daemons_path}" \
  RUNNER_LAUNCHCTL_BIN="${launchctl_stub}" \
  ./svc.sh status
)"
grep -Fq "CPU limit: ${expected_default_cpu_quota}%" <<< "${status_output}"

(
  cd "${runner_dir}"
  RUNNER_LAUNCHD_USER_HOME="${temp_user_home}" \
  RUNNER_LAUNCH_PATH="${launch_daemons_path}" \
  RUNNER_LAUNCHCTL_BIN="${launchctl_stub}" \
  ./svc.sh set-cpu-limit 175
)
[ "$(cat "${runner_dir}/.cpu-quota")" = "175" ]

cpulimit_log="${temp_dir}/cpulimit.log"
mkdir -p "${runner_dir}/tools/bin"
cat > "${runner_dir}/tools/bin/cpulimit" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" > "${RUNNER_TEST_CPULIMIT_LOG:?}"
sleep 2
EOF
chmod +x "${runner_dir}/tools/bin/cpulimit"
(
  cd "${runner_dir}"
  RUNNER_LOG_PRUNE_INTERVAL_SECONDS=0 \
  RUNNER_TEST_CPULIMIT_LOG="${cpulimit_log}" \
    ./runsvc.sh
)
grep -Eq '^--limit 175 --include-children --pid [0-9]+$' "${cpulimit_log}"

cat > "${runner_dir}/externals/node20/bin/node" <<'EOF'
#!/bin/bash
exec sleep 5
EOF
cat > "${runner_dir}/tools/bin/cpulimit" <<'EOF'
#!/bin/bash
exit 1
EOF
if (
  cd "${runner_dir}"
  RUNNER_LOG_PRUNE_INTERVAL_SECONDS=0 ./runsvc.sh
); then
  echo "expected runner service to stop when cpulimit exits"
  exit 1
fi

max_cpu_quota="$(( $(sysctl -n hw.ncpu) * 100 ))"
(
  cd "${runner_dir}"
  RUNNER_LAUNCHD_USER_HOME="${temp_user_home}" \
  RUNNER_LAUNCH_PATH="${launch_daemons_path}" \
  RUNNER_LAUNCHCTL_BIN="${launchctl_stub}" \
  ./svc.sh set-cpu-limit "${max_cpu_quota}"
)
[ "$(cat "${runner_dir}/.cpu-quota")" = "${max_cpu_quota}" ]

cat > "${runner_dir}/externals/node20/bin/node" <<'EOF'
#!/bin/bash
sleep 0.5
exit 0
EOF
rm -f "${cpulimit_log}"
cat > "${runner_dir}/tools/bin/cpulimit" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" > "${RUNNER_TEST_CPULIMIT_LOG:?}"
exit 1
EOF
chmod +x "${runner_dir}/tools/bin/cpulimit"
(
  cd "${runner_dir}"
  RUNNER_LOG_PRUNE_INTERVAL_SECONDS=0 \
  RUNNER_TEST_CPULIMIT_LOG="${cpulimit_log}" \
    ./runsvc.sh
)
if [ -f "${cpulimit_log}" ]; then
  echo "expected full-host CPU quota (${max_cpu_quota}%) to bypass cpulimit"
  exit 1
fi

log_dir="${runner_dir}/home/Library/Logs/actions.runner.example-org.smoke-runner"
diag_dir="${runner_dir}/_diag"
mkdir -p "${log_dir}" "${diag_dir}/blocks" "${diag_dir}/pages"

printf 'this line should rotate due to size threshold\n' > "${log_dir}/stdout.log"
printf 'stderr should stay below threshold\n' > "${log_dir}/stderr.log"
printf 'old rotated entry\n' > "${log_dir}/stdout.log.20250101-000000"
printf 'old runner log\n' > "${diag_dir}/Runner_20250101-000000-utc.log"
printf 'old worker log\n' > "${diag_dir}/Worker_20250101-000000-utc.log"
printf 'old block\n' > "${diag_dir}/blocks/old.block"
printf 'old page\n' > "${diag_dir}/pages/old.page"
printf 'new runner log\n' > "${diag_dir}/Runner_recent.log"
printf 'new block\n' > "${diag_dir}/blocks/recent.block"

touch -t 202501010000 "${log_dir}/stdout.log.20250101-000000"
touch -t 202501010000 "${diag_dir}/Runner_20250101-000000-utc.log"
touch -t 202501010000 "${diag_dir}/Worker_20250101-000000-utc.log"
touch -t 202501010000 "${diag_dir}/blocks/old.block"
touch -t 202501010000 "${diag_dir}/pages/old.page"

(
  cd "${runner_dir}"
  RUNNER_LOG_RETENTION_DAYS=7 \
  RUNNER_LOG_ROTATE_MAX_BYTES=10 \
  ./svc.sh prune-logs
)

[ -f "${log_dir}/stdout.log" ]
[ "$(wc -c < "${log_dir}/stdout.log")" -eq 0 ]
[ ! -f "${log_dir}/stdout.log.20250101-000000" ]
[ ! -f "${diag_dir}/Runner_20250101-000000-utc.log" ]
[ ! -f "${diag_dir}/Worker_20250101-000000-utc.log" ]
[ ! -f "${diag_dir}/blocks/old.block" ]
[ ! -f "${diag_dir}/pages/old.page" ]
[ -f "${diag_dir}/Runner_recent.log" ]
[ -f "${diag_dir}/blocks/recent.block" ]

rotated_stdout_count="$(find "${log_dir}" -maxdepth 1 -type f -name 'stdout.log.*' | wc -l | tr -d ' ')"
[ "${rotated_stdout_count}" -ge 1 ]

printf '%s\n' "2001" > "${process_state}"

(
  cd "${runner_dir}"
  RUNNER_LAUNCHD_USER_HOME="${temp_user_home}" \
  RUNNER_LAUNCH_PATH="${launch_daemons_path}" \
  RUNNER_LAUNCHCTL_BIN="${launchctl_stub}" \
  RUNNER_PGREP_BIN="${pgrep_stub}" \
  RUNNER_PKILL_BIN="${pkill_stub}" \
  RUNNER_TEST_PGREP_LOG="${pgrep_log}" \
  RUNNER_TEST_PKILL_LOG="${pkill_log}" \
  RUNNER_TEST_PROCESS_STATE="${process_state}" \
  ./svc.sh stop
)

[ ! -s "${process_state}" ]
grep -Fq "Runner\\.Listener" "${pgrep_log}"
grep -Fq "Runner\\.Listener" "${pkill_log}"

# Moving between launchd domains leaves exactly one loaded service.
domain_launchctl_stub="${temp_dir}/launchctl-domains"
loaded_services="${temp_dir}/loaded-services"
cat > "${domain_launchctl_stub}" <<'EOF'
#!/bin/bash
state="${RUNNER_TEST_LOADED_SERVICES:?}"
touch "${state}"
case "$1" in
  print) grep -Fxq "$2" "${state}" ;;
  bootout)
    [ "${RUNNER_TEST_BOOTOUT_FAILS:-0}" = "1" ] && exit 1
    grep -Fxv "$2" "${state}" > "${state}.tmp" || true
    mv "${state}.tmp" "${state}"
    ;;
  bootstrap) printf '%s/%s\n' "$2" "$(basename "$3" .plist)" >> "${state}" ;;
  *) exit 0 ;;
esac
EOF
chmod +x "${domain_launchctl_stub}"

svc_in_domain() {
  local mode="$1"
  shift
  (
    cd "${runner_dir}"
    RUNNER_LAUNCHD_DOMAIN_MODE="${mode}" \
    RUNNER_LAUNCHD_USER_HOME="${temp_user_home}" \
    RUNNER_LAUNCH_PATH="${launch_daemons_path}" \
    RUNNER_LAUNCHCTL_BIN="${domain_launchctl_stub}" \
    RUNNER_TEST_LOADED_SERVICES="${loaded_services}" \
    "$@"
  )
}

label="actions.runner.example-org.smoke-runner"
agent_plist_path="${temp_user_home}/Library/LaunchAgents/${label}.plist"
printf 'system/%s\n' "${label}" > "${loaded_services}"
[ -f "${plist_path}" ]

# A LaunchDaemon that will not stop keeps its plist, and no agent starts.
if svc_in_domain user env RUNNER_TEST_BOOTOUT_FAILS=1 ./svc.sh install >/dev/null 2>&1; then
  echo "expected install to fail while the LaunchDaemon is still loaded"
  exit 1
fi
[ -f "${plist_path}" ]
[ ! -e "${agent_plist_path}" ] || { echo "failed migration published the user agent"; exit 1; }
if svc_in_domain user env RUNNER_TEST_BOOTOUT_FAILS=1 ./svc.sh start >/dev/null 2>&1; then
  echo "expected start to fail while the LaunchDaemon is still loaded"
  exit 1
fi
[ "$(cat "${loaded_services}")" = "system/${label}" ]

svc_in_domain user ./svc.sh install
[ ! -e "${plist_path}" ] || { echo "user-domain install left the LaunchDaemon behind"; exit 1; }
[ "$(cat "${loaded_services}")" = "user/$(id -u)/${label}" ]
[ "$(plutil -extract LimitLoadToSessionType raw -o - "${agent_plist_path}")" = "Background" ]
if plutil -extract UserName raw -o - "${agent_plist_path}" >/dev/null 2>&1; then
  echo "user-domain agent must not set UserName"
  exit 1
fi

# Stopping from either mode stops the agent, so KeepAlive cannot respawn it.
svc_in_domain system ./svc.sh stop >/dev/null
[ ! -s "${loaded_services}" ]

printf 'user/%s/%s\n' "$(id -u)" "${label}" > "${loaded_services}"
svc_in_domain system ./svc.sh install
[ ! -e "${agent_plist_path}" ] || { echo "system install left the user agent behind"; exit 1; }
[ -f "${plist_path}" ]
[ "$(cat "${loaded_services}")" = "system/${label}" ]
