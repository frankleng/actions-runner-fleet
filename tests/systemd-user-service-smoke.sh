#!/bin/bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
temp_dir="$(mktemp -d)"
trap 'rm -rf "${temp_dir}"' EXIT
runner_dir="${temp_dir}/runner"
unit_dir="${temp_dir}/units"
systemctl_stub="${temp_dir}/systemctl"
systemctl_log="${temp_dir}/systemctl.log"
loginctl_stub="${temp_dir}/loginctl"
loginctl_log="${temp_dir}/loginctl.log"
nproc_stub="${temp_dir}/nproc"
registry_path="${temp_dir}/runners.tsv"

mkdir -p "${runner_dir}/bin" "${runner_dir}/_diag"
mkdir -p "${temp_dir}/host-tools/pnpm-tools/bin"
cat > "${temp_dir}/host-tools/pnpm-tools/bin/wrangler" <<'EOF'
#!/bin/sh
printf '4.69.0\n'
EOF
chmod u+x "${temp_dir}/host-tools/pnpm-tools/bin/wrangler"
cp "${ROOT_DIR}/overlay/svc-systemd-user.sh" "${runner_dir}/svc.sh"
cp "${ROOT_DIR}/overlay/save-cpu-quota.mjs" "${runner_dir}/.kit-save-cpu-quota.mjs"
cp "${ROOT_DIR}/overlay/env.sh" "${runner_dir}/env.sh"
cp "${ROOT_DIR}/overlay/runsvc.sh" "${runner_dir}/bin/runsvc.sh"
cp "${ROOT_DIR}/overlay/bin/actions.runner.service.template" "${runner_dir}/bin/actions.runner.service.template"
chmod u+x "${runner_dir}/svc.sh" "${runner_dir}/env.sh" "${runner_dir}/bin/runsvc.sh"
printf '%s\n' '{"agentName":"ubuntu-runner-1","gitHubUrl":"https://github.com/example-org","workFolder":"_work"}' > "${runner_dir}/.runner"

cat > "${systemctl_stub}" <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> "${RUNNER_TEST_SYSTEMCTL_LOG:?}"
case "$*" in
  *"is-active --quiet"*) exit 0 ;;
  *"show -p MainPID --value"*) echo 4242 ;;
esac
EOF
chmod u+x "${systemctl_stub}"

cat > "${loginctl_stub}" <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> "${RUNNER_TEST_LOGINCTL_LOG:?}"
case "$*" in
  show-user*) echo "no" ;;
esac
EOF
chmod u+x "${loginctl_stub}"

cat > "${nproc_stub}" <<'EOF'
#!/bin/sh
printf '6\n'
EOF
chmod u+x "${nproc_stub}"

RUNNER_PROVISION_SCRIPT_PATH="${ROOT_DIR}/provision-runner-tooling.sh" \
RUNNER_HOST_TOOLS_DIR="${temp_dir}/host-tools" \
RUNNER_PNPM_STORE_DIR="${temp_dir}/pnpm-store" \
RUNNER_LOGINCTL_BIN="${loginctl_stub}" RUNNER_TEST_LOGINCTL_LOG="${loginctl_log}" \
RUNNER_NPROC_BIN="${nproc_stub}" \
RUNNER_SYSTEMCTL_BIN="${systemctl_stub}" RUNNER_SYSTEMD_USER_DIR="${unit_dir}" RUNNER_TEST_SYSTEMCTL_LOG="${systemctl_log}" "${runner_dir}/svc.sh" install
status_output="$(RUNNER_NPROC_BIN="${nproc_stub}" RUNNER_SYSTEMCTL_BIN="${systemctl_stub}" RUNNER_SYSTEMD_USER_DIR="${unit_dir}" RUNNER_TEST_SYSTEMCTL_LOG="${systemctl_log}" "${runner_dir}/svc.sh" status)"

unit_path="${unit_dir}/actions.runner.example-org.ubuntu-runner-1.service"
[ -f "${unit_path}" ]
grep -Fq "WorkingDirectory=${runner_dir}" "${unit_path}"
grep -Fq "ExecStart=${runner_dir}/runsvc.sh" "${unit_path}"
grep -Fq "Slice=runners.slice" "${unit_path}"
slice_defaults="${unit_dir}/runners.slice.d/10-fleet-memory.conf"
grep -Fxq '[Slice]' "${slice_defaults}"
grep -Fxq 'MemoryHigh=65%' "${slice_defaults}"
grep -Fxq 'MemoryMax=90%' "${slice_defaults}"
grep -Fxq 'MemorySwapMax=2G' "${slice_defaults}"
grep -Fq "CPUQuota=300%" "${unit_path}"
# The user manager's login-session variables never reach the listener.
for session_variable in SSH_AUTH_SOCK GPG_AGENT_INFO DBUS_SESSION_BUS_ADDRESS DISPLAY XAUTHORITY XDG_RUNTIME_DIR; do
  grep -Eq "^UnsetEnvironment=(.* )?${session_variable}( |$)" "${unit_path}"
done
grep -Fxq "300" "${runner_dir}/.cpu-quota"
grep -Fq "Started:" <<< "${status_output}"
grep -Fq "CPU limit: 300%" <<< "${status_output}"
grep -Fq "4242 0 actions.runner.example-org.ubuntu-runner-1" <<< "${status_output}"
grep -Fq -- "--user daemon-reload" "${systemctl_log}"
grep -Fq -- "--user enable actions.runner.example-org.ubuntu-runner-1.service" "${systemctl_log}"
grep -Fq -- "enable-linger $(id -un)" "${loginctl_log}"
grep -Fq -- "--user set-property --runtime actions.runner.example-org.ubuntu-runner-1.service CPUQuota=300%" "${systemctl_log}"

if RUNNER_NPROC_BIN="${nproc_stub}" RUNNER_SYSTEMCTL_BIN="${systemctl_stub}" RUNNER_SYSTEMD_USER_DIR="${unit_dir}" RUNNER_TEST_SYSTEMCTL_LOG="${systemctl_log}" "${runner_dir}/svc.sh" set-cpu-limit 601 >"${temp_dir}/quota.out" 2>"${temp_dir}/quota.err"; then
  echo "expected a CPU quota above the available CPU capacity to fail" >&2
  exit 1
fi
grep -Fq "must not exceed 600% (6 logical CPUs available)" "${temp_dir}/quota.err"

RUNNER_NPROC_BIN="${nproc_stub}" RUNNER_SYSTEMCTL_BIN="${systemctl_stub}" RUNNER_SYSTEMD_USER_DIR="${unit_dir}" RUNNER_TEST_SYSTEMCTL_LOG="${systemctl_log}" "${runner_dir}/svc.sh" set-cpu-limit 175

grep -Fq "CPUQuota=175%" "${unit_path}"
grep -Fxq "175" "${runner_dir}/.cpu-quota"
grep -Fq -- "--user set-property --runtime actions.runner.example-org.ubuntu-runner-1.service CPUQuota=175%" "${systemctl_log}"

# Drift still needs a live update even if the saved quota is already correct.
ln "${runner_dir}/.cpu-quota" "${temp_dir}/previous-quota"
: > "${systemctl_log}"
RUNNER_NPROC_BIN="${nproc_stub}" RUNNER_SYSTEMCTL_BIN="${systemctl_stub}" RUNNER_SYSTEMD_USER_DIR="${unit_dir}" RUNNER_TEST_SYSTEMCTL_LOG="${systemctl_log}" "${runner_dir}/svc.sh" set-cpu-limit 175 --defer-reload
[ "${runner_dir}/.cpu-quota" -ef "${temp_dir}/previous-quota" ]
grep -Fq -- "--user set-property --runtime actions.runner.example-org.ubuntu-runner-1.service CPUQuota=175%" "${systemctl_log}"
if grep -Fq -- "--user daemon-reload" "${systemctl_log}"; then
  echo "expected a deferred reload" >&2
  exit 1
fi

printf 'ubuntu-runner-1\t%s\n' "${runner_dir}" > "${registry_path}"
if RUNNER_SERVICE_MANAGER_OVERRIDE=systemd-user RUNNER_REGISTRY_PATH="${registry_path}" RUNNER_NPROC_BIN="${nproc_stub}" RUNNER_SYSTEMCTL_BIN="${systemctl_stub}" RUNNER_SYSTEMD_USER_DIR="${unit_dir}" RUNNER_TEST_SYSTEMCTL_LOG="${systemctl_log}" "${ROOT_DIR}/manage-runners.sh" set-cpu-limit ubuntu-runner-1 601 >"${temp_dir}/manage-quota.out" 2>"${temp_dir}/manage-quota.err"; then
  echo "expected manage-runners.sh to reject a CPU quota above the available capacity" >&2
  exit 1
fi
grep -Fq "between 1% and 600% (6 logical CPUs available)" "${temp_dir}/manage-quota.err"

# The pre-install CLI path must also ignore a leftover shared temporary name.
mkdir "${temp_dir}/uninstalled"
printf 'uninstalled\t%s\n' "${temp_dir}/uninstalled" >> "${registry_path}"
ln -s "${temp_dir}/previous-quota" "${temp_dir}/uninstalled/.cpu-quota.tmp"
RUNNER_SERVICE_MANAGER_OVERRIDE=systemd-user RUNNER_REGISTRY_PATH="${registry_path}" RUNNER_NPROC_BIN="${nproc_stub}" "${ROOT_DIR}/manage-runners.sh" set-cpu-limit uninstalled 150
grep -Fxq '175' "${temp_dir}/previous-quota"
grep -Fxq '150' "${temp_dir}/uninstalled/.cpu-quota"

# Downsizing the host must not make a saved, formerly valid quota hide service status.
printf '999999\n' > "${runner_dir}/.cpu-quota"
resized_status="$(RUNNER_NPROC_BIN="${nproc_stub}" RUNNER_SYSTEMCTL_BIN="${systemctl_stub}" RUNNER_SYSTEMD_USER_DIR="${unit_dir}" RUNNER_TEST_SYSTEMCTL_LOG="${systemctl_log}" "${runner_dir}/svc.sh" status 2>"${temp_dir}/resize.err")"
printf '%s\n' "${resized_status}" | grep -q 'CPU limit: 600%'
grep -q 'host ceiling' "${temp_dir}/resize.err"

# A runner self-update replaces bin/ with upstream files. The upstream service
# template uses {{Description}} and {{User}}; rendering it produced units that
# failed at boot with status 217/USER. Simulate that update.
printf '175\n' > "${runner_dir}/.cpu-quota"
cat > "${runner_dir}/bin/actions.runner.service.template" <<'UPSTREAM'
[Unit]
Description={{Description}}

[Service]
ExecStart={{RunnerRoot}}/runsvc.sh
User={{User}}

[Install]
WantedBy=multi-user.target
UPSTREAM
printf '#!/bin/bash\necho upstream runsvc\n' > "${runner_dir}/bin/runsvc.sh"
cp "${unit_path}" "${temp_dir}/unit.before"

# Without the kit on disk, refuse to overwrite a working unit with a broken one.
if RUNNER_NPROC_BIN="${nproc_stub}" RUNNER_SYSTEMCTL_BIN="${systemctl_stub}" RUNNER_SYSTEMD_USER_DIR="${unit_dir}" RUNNER_TEST_SYSTEMCTL_LOG="${systemctl_log}" "${runner_dir}/svc.sh" set-cpu-limit 150 >"${temp_dir}/upstream.out" 2>"${temp_dir}/upstream.err"; then
  echo "expected rendering an upstream template to fail" >&2
  exit 1
fi
grep -Fq "unrendered placeholders" "${temp_dir}/upstream.err"
cmp -s "${unit_path}" "${temp_dir}/unit.before"

# With the kit recorded in .kit-root, render from the kit's template instead.
printf '%s\n' "${ROOT_DIR}" > "${runner_dir}/.kit-root"
RUNNER_NPROC_BIN="${nproc_stub}" RUNNER_SYSTEMCTL_BIN="${systemctl_stub}" RUNNER_SYSTEMD_USER_DIR="${unit_dir}" RUNNER_TEST_SYSTEMCTL_LOG="${systemctl_log}" "${runner_dir}/svc.sh" set-cpu-limit 150
! grep -q '{{' "${unit_path}"
grep -Fq "Description=GitHub Actions Runner (ubuntu-runner-1)" "${unit_path}"
grep -Fq "CPUQuota=150%" "${unit_path}"
RUNNER_HOST_TOOLS_DIR="${temp_dir}/host-tools" RUNNER_PNPM_STORE_DIR="${temp_dir}/pnpm-store" \
RUNNER_LOGINCTL_BIN="${loginctl_stub}" RUNNER_TEST_LOGINCTL_LOG="${loginctl_log}" \
RUNNER_NPROC_BIN="${nproc_stub}" RUNNER_SYSTEMCTL_BIN="${systemctl_stub}" RUNNER_SYSTEMD_USER_DIR="${unit_dir}" RUNNER_TEST_SYSTEMCTL_LOG="${systemctl_log}" "${runner_dir}/svc.sh" install >/dev/null
cmp -s "${ROOT_DIR}/overlay/runsvc.sh" "${runner_dir}/runsvc.sh"

# Installation must not guess a replacement for an empty saved quota.
: > "${runner_dir}/.cpu-quota"
if RUNNER_HOST_TOOLS_DIR="${temp_dir}/host-tools" RUNNER_PNPM_STORE_DIR="${temp_dir}/pnpm-store" \
  RUNNER_LOGINCTL_BIN="${loginctl_stub}" RUNNER_TEST_LOGINCTL_LOG="${loginctl_log}" \
  RUNNER_NPROC_BIN="${nproc_stub}" RUNNER_SYSTEMCTL_BIN="${systemctl_stub}" RUNNER_SYSTEMD_USER_DIR="${unit_dir}" RUNNER_TEST_SYSTEMCTL_LOG="${systemctl_log}" "${runner_dir}/svc.sh" install >/dev/null 2>&1; then
  echo "expected an empty saved quota to block installation" >&2
  exit 1
fi
[ -f "${runner_dir}/.cpu-quota" ] && [ ! -s "${runner_dir}/.cpu-quota" ]
