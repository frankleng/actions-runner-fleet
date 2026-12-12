#!/bin/bash

set -euo pipefail

SOURCE="${BASH_SOURCE[0]}"
while [ -h "$SOURCE" ]; do
  DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
  SOURCE="$(readlink "$SOURCE")"
  [[ $SOURCE != /* ]] && SOURCE="$DIR/$SOURCE"
done
SCRIPT_DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"

ROOT_DIR="${SCRIPT_DIR}"
source "${SCRIPT_DIR}/platform.sh"
DRY_RUN=0
PRINT_ENV=0
PRINT_MANIFEST=0
WRITE_ENV=0

NODE_VERSION="24.19.0"
PNPM_VERSION="11.20.0"
WRANGLER_VERSION="4.69.0"
PULUMI_VERSION="3.143.0"
AWS_VERSION="2.36.22"
CPULIMIT_VERSION="0.2"
CPULIMIT_SHA256="64312f9ac569ddcadb615593cd002c94b76e93a0d4625d3ce1abb49e08e2c2da"
CPULIMIT_MACOS_PATCH_PATH="${SCRIPT_DIR}/patches/cpulimit-0.2-macos.patch"
CCACHE_VERSION="4.14.2"
CCACHE_DARWIN_SHA256="cf240009630b605b775c7c5c7b7105a3b196c79f31af322c1557969aa28003fc"

usage() {
  cat <<EOF
Usage:
  ./provision-runner-tooling.sh [--root PATH] [--dry-run] [--print-env] [--print-manifest] [--write-env]

Installs a pinned toolchain for the runner root. Version-pinned tools and the
pnpm store are shared by every runner on the host; only symlinks, pnpm shims,
and runtime state live under the runner root. --write-env refreshes the
runner's .env, .path, and home .npmrc without reinstalling anything.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --root)
      ROOT_DIR="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --print-env)
      PRINT_ENV=1
      shift
      ;;
    --print-manifest)
      PRINT_MANIFEST=1
      shift
      ;;
    --write-env)
      WRITE_ENV=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

# Per-runner state stays under the runner root; everything version-pinned and
# content-addressed is shared by all runners on this host.
TOOLS_DIR="${ROOT_DIR}/tools"
HOST_TOOLS_DIR="${RUNNER_HOST_TOOLS_DIR:-${SCRIPT_DIR}/host-tools}"
LOCAL_BIN_DIR="${TOOLS_DIR}/bin"
PNPM_GLOBAL_DIR="${TOOLS_DIR}/pnpm-global"
PNPM_HOME="${PNPM_GLOBAL_DIR}"
PNPM_BIN_DIR="${PNPM_HOME}/bin"
COREPACK_HOME="${HOST_TOOLS_DIR}/corepack"
PNPM_TOOLS_DIR="${HOST_TOOLS_DIR}/pnpm-tools"
PNPM_TOOLS_BIN_DIR="${PNPM_TOOLS_DIR}/bin"
PNPM_STORE_DIR="${RUNNER_PNPM_STORE_DIR:-${SCRIPT_DIR}/.pnpm-store}"
NPM_CACHE_DIR="${HOST_TOOLS_DIR}/npm-cache"
PULUMI_HOME="${HOST_TOOLS_DIR}/pulumi-home"
RUNNER_HOME="${ROOT_DIR}/home"
# Jobs must not inherit the service user's XDG directories: tools such as
# wrangler, gh, and pnpm read them before HOME, so an inherited
# XDG_CONFIG_HOME would hand every job the host account's own logins.
RUNNER_XDG_CONFIG_HOME="${RUNNER_HOME}/.config"
RUNNER_XDG_CACHE_HOME="${RUNNER_HOME}/.cache"
RUNNER_XDG_DATA_HOME="${RUNNER_HOME}/.local/share"
RUNNER_XDG_STATE_HOME="${RUNNER_HOME}/.local/state"
RUNNER_TMP="${ROOT_DIR}/tmp"
RUNNER_TEMP="${ROOT_DIR}/_work/_temp"
RUNNER_TOOL_CACHE="${RUNNER_SHARED_TOOL_CACHE:-${HOST_TOOLS_DIR}/tool-cache}"
NODE_ARCH="${RUNNER_NODE_ARCH}"
NODE_INSTALL_DIR="${RUNNER_TOOL_CACHE}/node/${NODE_VERSION}/${NODE_ARCH}"
NODE_BIN_DIR="${NODE_INSTALL_DIR}/bin"
NODE_COMPLETE_MARKER="${RUNNER_TOOL_CACHE}/node/${NODE_VERSION}/${NODE_ARCH}.complete"
PULUMI_INSTALL_DIR="${HOST_TOOLS_DIR}/pulumi/${PULUMI_VERSION}"
AWS_INSTALL_DIR="${HOST_TOOLS_DIR}/aws-cli/${AWS_VERSION}"
CPULIMIT_INSTALL_DIR="${HOST_TOOLS_DIR}/cpulimit/${CPULIMIT_VERSION}"
CPULIMIT_BIN_PATH="${CPULIMIT_INSTALL_DIR}/cpulimit"
CCACHE_INSTALL_DIR="${HOST_TOOLS_DIR}/ccache/${CCACHE_VERSION}"
CCACHE_BIN_PATH="${CCACHE_INSTALL_DIR}/ccache"
# One compiler cache per host: ccache is safe for concurrent runners, and
# Xcode jobs regenerate their native projects, so only a content-addressed
# cache survives between builds. ccache evicts least-recently-used results to
# stay under the size limit.
CCACHE_STORE_DIR="${HOST_TOOLS_DIR}/ccache-store"
CCACHE_MAX_SIZE_PATH="${HOST_TOOLS_DIR}/ccache-max-size"
if [ -n "${RUNNER_CCACHE_MAX_SIZE:-}" ]; then
  CCACHE_MAX_SIZE="${RUNNER_CCACHE_MAX_SIZE}"
elif [ -f "${CCACHE_MAX_SIZE_PATH}" ] && [ ! -L "${CCACHE_MAX_SIZE_PATH}" ]; then
  CCACHE_MAX_SIZE="$(tr -d '[:space:]' < "${CCACHE_MAX_SIZE_PATH}")"
else
  CCACHE_MAX_SIZE="8G"
fi
if [ "${RUNNER_SERVICE_MANAGER}" = "launchd" ]; then
  AWS_BIN_PATH="${AWS_INSTALL_DIR}/aws"
  AWS_PACKAGE_URL="${RUNNER_AWS_PACKAGE_URL:-https://awscli.amazonaws.com/AWSCLIV2-${AWS_VERSION}.pkg}"
else
  AWS_BIN_PATH="${AWS_INSTALL_DIR}/v2/current/bin/aws"
  AWS_PACKAGE_URL="${RUNNER_AWS_PACKAGE_URL:-https://awscli.amazonaws.com/awscli-exe-linux-x86_64-${AWS_VERSION}.zip}"
fi
MANIFEST_PATH="${TOOLS_DIR}/runner-tooling.env"
# Commands jobs expect from a GitHub-hosted image that a host may have installed
# only in the account's home. Each one is linked into the runner's tools/bin, so
# jobs get that command and not the rest of the directory it came from.
CARRIED_HOST_COMMANDS="gh"

# The account's home from its passwd entry: provisioning may run with HOME
# already pointing at a runner home.
account_home_directory() {
  local user home

  user="$(id -un 2>/dev/null)" || return 0
  case "${user}" in
    ''|*[!A-Za-z0-9._-]*) return 0 ;;
  esac
  eval "home=~${user}"
  case "${home}" in
    /?*) printf '%s\n' "${home%/}" ;;
  esac
}

AMBIENT_HOME="${HOME:-}"
AMBIENT_HOME="${AMBIENT_HOME%/}"
ACCOUNT_HOME="$(account_home_directory)"

path_is_within() {
  case "$1" in
    "$2"|"$2"/*) return 0 ;;
  esac
  return 1
}

# Jobs must not run the host account's personal tools (a ~/.local/bin compiler
# wrapper, its own gh, node, or pnpm globals) ahead of or instead of the
# runner's. A kit directory inside the home still counts as the kit's: the
# default checkout is ~/actions-runner.
is_host_home_path_entry() {
  local entry="${1%/}" home owner

  for home in "${AMBIENT_HOME}" "${ACCOUNT_HOME}"; do
    [ -n "${home}" ] || continue
    path_is_within "${entry}" "${home}" || continue
    for owner in "${ROOT_DIR}" "${HOST_TOOLS_DIR}"; do
      if [ "${#owner}" -gt "${#home}" ] && path_is_within "${entry}" "${owner}"; then
        continue 2
      fi
    done
    return 0
  done
  return 1
}

is_filtered_path_entry() {
  local entry="$1"

  # Empty and relative entries resolve against each step's working directory.
  case "${entry}" in
    /*) ;;
    *) return 0 ;;
  esac

  is_host_home_path_entry "${entry}"
}

# Print the first executable regular file named $1 in the colon-separated $2.
find_command_in_path() {
  local command_name="$1" entry
  local -a entries

  IFS=':' read -r -a entries <<< "$2"
  for entry in "${entries[@]+"${entries[@]}"}"; do
    [ -n "${entry}" ] || continue
    if [ -f "${entry}/${command_name}" ] && [ -x "${entry}/${command_name}" ]; then
      printf '%s\n' "${entry}/${command_name}"
      return 0
    fi
  done
  return 1
}

# Link each carried command that only a dropped home entry provides into
# tools/bin. A regular file there is not the kit's and stays untouched; a kit
# link goes once the runner PATH provides the command itself.
carry_host_commands() {
  local current_path="$1" runner_path home_path="" command_name link_path candidate entry
  local -a entries

  runner_path="$(build_runner_path "${current_path}")"
  runner_path=":${runner_path}:"
  runner_path="${runner_path//":${LOCAL_BIN_DIR}:"/:}"
  IFS=':' read -r -a entries <<< "${current_path}"
  for entry in "${entries[@]+"${entries[@]}"}"; do
    case "${entry}" in
      /*) is_host_home_path_entry "${entry}" && home_path="${home_path}:${entry}" ;;
    esac
  done

  for command_name in ${CARRIED_HOST_COMMANDS}; do
    link_path="${LOCAL_BIN_DIR}/${command_name}"
    if [ -e "${link_path}" ] && [ ! -L "${link_path}" ]; then
      continue
    fi
    if find_command_in_path "${command_name}" "${runner_path}" >/dev/null; then
      rm -f "${link_path}"
      continue
    fi
    if candidate="$(find_command_in_path "${command_name}" "${home_path#:}")"; then
      ln -sfn "${candidate}" "${link_path}"
    elif [ ! -x "${link_path}" ]; then
      # Keep a working link from an earlier run whose PATH had the command.
      rm -f "${link_path}"
    fi
  done
}

append_unique_path_entry() {
  local current="$1"
  local entry="$2"

  if [ -z "${entry}" ]; then
    printf '%s\n' "${current}"
    return 0
  fi

  case ":${current}:" in
    *":${entry}:"*)
      printf '%s\n' "${current}"
      ;;
    *)
      if [ -n "${current}" ]; then
        printf '%s:%s\n' "${current}" "${entry}"
      else
        printf '%s\n' "${entry}"
      fi
      ;;
  esac
}

sanitize_path() {
  local current_path="$1"
  local sanitized=""
  local entry
  local IFS=':'

  read -r -a entries <<< "${current_path}"
  for entry in "${entries[@]}"; do
    if is_filtered_path_entry "${entry}"; then
      continue
    fi
    sanitized="$(append_unique_path_entry "${sanitized}" "${entry}")"
  done

  printf '%s\n' "${sanitized}"
}

build_runner_path() {
  local current_path="${1:-/usr/bin:/bin:/usr/sbin:/sbin}"
  local runner_path=""
  local ambient_path
  local entry

  ambient_path="$(sanitize_path "${current_path}")"
  # pnpm 10 uses PNPM_HOME itself for global shims; pnpm 11+ uses
  # PNPM_HOME/bin. Match pnpm/setup by exposing both locations.
  for entry in "${LOCAL_BIN_DIR}" "${PNPM_HOME}" "${PNPM_BIN_DIR}" "${NODE_BIN_DIR}"; do
    runner_path="$(append_unique_path_entry "${runner_path}" "${entry}")"
  done

  local IFS=':'
  read -r -a ambient_entries <<< "${ambient_path}"
  for entry in "${ambient_entries[@]}"; do
    runner_path="$(append_unique_path_entry "${runner_path}" "${entry}")"
  done

  printf '%s\n' "${runner_path}"
}

manifest_contents() {
  cat <<EOF
RUNNER_TOOL_NODE_VERSION=${NODE_VERSION}
RUNNER_TOOL_PNPM_VERSION=${PNPM_VERSION}
RUNNER_TOOL_WRANGLER_VERSION=${WRANGLER_VERSION}
RUNNER_TOOL_PULUMI_VERSION=${PULUMI_VERSION}
RUNNER_TOOL_AWS_VERSION=${AWS_VERSION}
RUNNER_TOOL_CPULIMIT_VERSION=${CPULIMIT_VERSION}
RUNNER_TOOL_CCACHE_VERSION=${CCACHE_VERSION}
EOF
}

env_file_lines() {
  printf 'LANG=%q\n' "${LANG:-en_US.UTF-8}"
  printf 'HOME=%q\n' "${RUNNER_HOME}"
  printf 'XDG_CONFIG_HOME=%q\n' "${RUNNER_XDG_CONFIG_HOME}"
  printf 'XDG_CACHE_HOME=%q\n' "${RUNNER_XDG_CACHE_HOME}"
  printf 'XDG_DATA_HOME=%q\n' "${RUNNER_XDG_DATA_HOME}"
  printf 'XDG_STATE_HOME=%q\n' "${RUNNER_XDG_STATE_HOME}"
  printf 'TMPDIR=%q\n' "${RUNNER_TMP}/managed-job"
  printf 'TMP=%q\n' "${RUNNER_TMP}/managed-job"
  printf 'TEMP=%q\n' "${RUNNER_TMP}/managed-job"
  printf 'RUNNER_TEMP=%q\n' "${RUNNER_TEMP}"
  printf 'RUNNER_TOOL_CACHE=%q\n' "${RUNNER_TOOL_CACHE}"
  printf 'PNPM_HOME=%q\n' "${PNPM_HOME}"
  printf 'COREPACK_HOME=%q\n' "${COREPACK_HOME}"
  printf 'PULUMI_HOME=%q\n' "${PULUMI_HOME}"
  # Keep the listener's per-runner IPC timeout across reconciles. Only copy
  # a literal value in the runner's supported range, never shell expressions.
  if [ -f "${ROOT_DIR}/.env" ] && [ ! -L "${ROOT_DIR}/.env" ]; then
    awk -F= '
      /^GITHUB_ACTIONS_RUNNER_CHANNEL_TIMEOUT=/ { found = 1; timeout = (NF == 2 ? $2 : "") }
      END {
        if (timeout ~ /^[0-9]+$/ && timeout + 0 >= 30 && timeout + 0 <= 300)
          printf "GITHUB_ACTIONS_RUNNER_CHANNEL_TIMEOUT=%d\n", timeout
        else if (found)
          print "Ignoring invalid GITHUB_ACTIONS_RUNNER_CHANNEL_TIMEOUT in .env (expected 30-300 seconds)" >> "/dev/stderr"
      }
    ' "${ROOT_DIR}/.env"
  fi
  if [ -f "${ROOT_DIR}/job-hooks/runner-job-started.sh" ]; then
    job_hook_env_lines
  fi
}

job_hook_env_lines() (
  # Preserve custom hooks across repeated provisioning without chaining our
  # wrappers to themselves. The .env file already uses trusted shell syntax.
  if [ -f "${ROOT_DIR}/.env" ]; then
    while IFS= read -r line; do
      case "${line}" in
        ACTIONS_RUNNER_HOOK_JOB_STARTED=*|ACTIONS_RUNNER_HOOK_JOB_COMPLETED=*|RUNNER_PREVIOUS_JOB_STARTED_HOOK=*|RUNNER_PREVIOUS_JOB_COMPLETED_HOOK=*)
          eval "${line}"
          ;;
      esac
    done < "${ROOT_DIR}/.env"
  fi
  for phase in STARTED COMPLETED; do
    hook_var="ACTIONS_RUNNER_HOOK_JOB_${phase}"
    previous_var="RUNNER_PREVIOUS_JOB_${phase}_HOOK"
    if [ "${phase}" = STARTED ]; then suffix=started; else suffix=completed; fi
    managed_hook="${ROOT_DIR}/job-hooks/runner-job-${suffix}.sh"
    previous_hook="${!hook_var:-}"
    if [ "${previous_hook}" = "${managed_hook}" ] || [ "${previous_hook}" -ef "${managed_hook}" ]; then
      previous_hook="${!previous_var:-}"
    fi
    if [ -n "${previous_hook}" ]; then
      printf '%s=%q\n' "${previous_var}" "${previous_hook}"
    else
      # Runner.Listener reads .env as key=value after a stock launcher update;
      # shell-quoted empty strings would become a literal two-quote hook path.
      printf '%s=\n' "${previous_var}"
    fi
    printf '%s=%q\n' "${hook_var}" "${managed_hook}"
  done
)

print_env() {
  local current_path="${PATH:-/usr/bin:/bin:/usr/sbin:/sbin}"

  env_file_lines
  printf 'PATH=%q\n' "$(build_runner_path "${current_path}")"
}

# Point package managers in runner jobs at the shared content-addressable
# stores; without this, every runner home accumulates a private copy. Both
# stores are safe for concurrent use by multiple runners on one filesystem.
write_npmrc() {
  local npmrc_path="${RUNNER_HOME}/.npmrc"
  local temp_npmrc_path="${npmrc_path}.tmp"

  {
    if [ -f "${npmrc_path}" ]; then
      grep -v \
        -e '^store-dir=' \
        -e '^cache=' \
        -e '^global-bin-dir=' \
        -e '^global-dir=' \
        -e '^prefix=' \
        "${npmrc_path}" || true
    fi
    printf 'store-dir=%s\n' "${PNPM_STORE_DIR}"
    printf 'cache=%s\n' "${NPM_CACHE_DIR}"
  } > "${temp_npmrc_path}"
  mv "${temp_npmrc_path}" "${npmrc_path}"
}

sanitize_pnpm_global_config() {
  local config_path="${RUNNER_HOME}/.config/pnpm/config.yaml"
  local temp_config_path="${config_path}.tmp"

  if [ ! -f "${config_path}" ]; then
    return 0
  fi

  # PNPM_HOME owns the global layout. Remove old explicit path settings so a
  # prior `pnpm config set --global` cannot override the provisioned home/bin
  # relationship. Preserve every unrelated global setting.
  grep -Ev \
    '^(global-bin-dir|global-dir|globalBinDir|globalDir|prefix):([[:space:]]|$)' \
    "${config_path}" > "${temp_config_path}" || true
  mv "${temp_config_path}" "${config_path}"
}

write_env_files() {
  local env_path="${ROOT_DIR}/.env"
  local path_path="${ROOT_DIR}/.path"
  local current_path="${PATH:-/usr/bin:/bin:/usr/sbin:/sbin}"

  mkdir -p \
    "${RUNNER_HOME}/Library/Logs" \
    "${RUNNER_XDG_CONFIG_HOME}" \
    "${RUNNER_XDG_CACHE_HOME}" \
    "${RUNNER_XDG_DATA_HOME}" \
    "${RUNNER_XDG_STATE_HOME}" \
    "${RUNNER_TMP}" \
    "${RUNNER_TMP}/managed-job" \
    "${RUNNER_TEMP}" \
    "${LOCAL_BIN_DIR}" \
    "${PNPM_BIN_DIR}"

  ensure_exec_wrapper "${PNPM_TOOLS_BIN_DIR}/wrangler" "${LOCAL_BIN_DIR}/wrangler"
  carry_host_commands "${current_path}"
  env_file_lines > "${env_path}.tmp"
  build_runner_path "${current_path}" > "${path_path}.tmp"
  mv "${env_path}.tmp" "${env_path}"
  mv "${path_path}.tmp" "${path_path}"
  write_npmrc
  sanitize_pnpm_global_config
}

ensure_directory() {
  if [ "${DRY_RUN}" -eq 1 ]; then
    return 0
  fi

  mkdir -p "$1"
}

ensure_symlink() {
  local target="$1"
  local link_path="$2"

  if [ "${DRY_RUN}" -eq 1 ]; then
    return 0
  fi

  mkdir -p "$(dirname "${link_path}")"
  ln -sfn "${target}" "${link_path}"
}

# pnpm command launchers resolve their backing module relative to $0. Symlinking
# one into a runner-local bin directory therefore makes it search for the
# shared virtual store under the runner root. Use a wrapper so the shared
# launcher sees its real path and retains the module resolution pnpm generated.
ensure_exec_wrapper() {
  local target="$1"
  local wrapper_path="$2"
  local temp_wrapper_path="${wrapper_path}.tmp"

  if [ "${DRY_RUN}" -eq 1 ]; then
    return 0
  fi
  if [ ! -x "${target}" ]; then
    echo "runner tool launcher is missing or not executable: ${target}" >&2
    exit 1
  fi

  mkdir -p "$(dirname "${wrapper_path}")"
  printf '#!/bin/bash\nexec %q "$@"\n' "${target}" > "${temp_wrapper_path}"
  chmod u+x "${temp_wrapper_path}"
  mv "${temp_wrapper_path}" "${wrapper_path}"
}

download_node() {
  local temp_dir archive_name extract_dir
  temp_dir="$(mktemp -d)"
  archive_name="node-v${NODE_VERSION}-${RUNNER_NODE_PLATFORM}.tar.gz"
  extract_dir="${temp_dir}/node-extract"

  mkdir -p "${extract_dir}"
  curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/${archive_name}" -o "${temp_dir}/${archive_name}"
  tar -xzf "${temp_dir}/${archive_name}" -C "${extract_dir}"
  mkdir -p "$(dirname "${NODE_INSTALL_DIR}")"
  rm -rf "${NODE_INSTALL_DIR}"
  mv "${extract_dir}/node-v${NODE_VERSION}-${RUNNER_NODE_PLATFORM}" "${NODE_INSTALL_DIR}"
  touch "${NODE_COMPLETE_MARKER}"
  rm -rf "${temp_dir}"
}

install_node() {
  if [ -x "${NODE_BIN_DIR}/node" ] && [ -f "${NODE_COMPLETE_MARKER}" ]; then
    return 0
  fi

  if [ "${DRY_RUN}" -eq 1 ]; then
    return 0
  fi

  download_node
}

install_pnpm() {
  local installed_version=""

  if [ -x "${PNPM_BIN_DIR}/pnpm" ]; then
    installed_version="$(
      COREPACK_HOME="${COREPACK_HOME}" \
      PATH="${LOCAL_BIN_DIR}:${PNPM_BIN_DIR}:${NODE_BIN_DIR}:${PATH}" \
        "${PNPM_BIN_DIR}/pnpm" --version 2>/dev/null || true
    )"
  fi
  if [ "${installed_version}" = "${PNPM_VERSION}" ]; then
    return 0
  fi

  if [ "${DRY_RUN}" -eq 1 ]; then
    return 0
  fi

  mkdir -p "${PNPM_BIN_DIR}" "${COREPACK_HOME}"
  COREPACK_HOME="${COREPACK_HOME}" PATH="${NODE_BIN_DIR}:${PATH}" \
    "${NODE_BIN_DIR}/corepack" install --global "pnpm@${PNPM_VERSION}"
  COREPACK_HOME="${COREPACK_HOME}" PATH="${NODE_BIN_DIR}:${PATH}" \
    "${NODE_BIN_DIR}/corepack" enable --install-directory "${PNPM_BIN_DIR}" pnpm

  installed_version="$(
    COREPACK_HOME="${COREPACK_HOME}" \
    PATH="${LOCAL_BIN_DIR}:${PNPM_BIN_DIR}:${NODE_BIN_DIR}:${PATH}" \
      "${PNPM_BIN_DIR}/pnpm" --version
  )"
  [ "${installed_version}" = "${PNPM_VERSION}" ] || {
    echo "pnpm ${PNPM_VERSION} verification failed: ${installed_version}" >&2
    exit 1
  }
}

install_wrangler() {
  local version_output=""

  if [ -x "${PNPM_TOOLS_BIN_DIR}/wrangler" ]; then
    version_output="$(PATH="${PNPM_TOOLS_BIN_DIR}:${PNPM_BIN_DIR}:${NODE_BIN_DIR}:${PATH}" "${PNPM_TOOLS_BIN_DIR}/wrangler" --version 2>/dev/null || true)"
  fi

  if [ "${version_output}" != "${WRANGLER_VERSION}" ]; then
    if [ "${DRY_RUN}" -eq 1 ]; then
      return 0
    fi

    mkdir -p "${PNPM_TOOLS_BIN_DIR}" "${PNPM_STORE_DIR}"
    COREPACK_HOME="${COREPACK_HOME}" PNPM_HOME="${PNPM_HOME}" \
    PATH="${PNPM_TOOLS_BIN_DIR}:${PNPM_BIN_DIR}:${NODE_BIN_DIR}:${PATH}" \
      "${PNPM_BIN_DIR}/pnpm" add --global \
        --global-dir "${PNPM_TOOLS_DIR}" \
        --global-bin-dir "${PNPM_TOOLS_BIN_DIR}" \
        --store-dir "${PNPM_STORE_DIR}" \
        "wrangler@${WRANGLER_VERSION}"

    version_output="$(PATH="${PNPM_TOOLS_BIN_DIR}:${PNPM_BIN_DIR}:${NODE_BIN_DIR}:${PATH}" "${PNPM_TOOLS_BIN_DIR}/wrangler" --version)"
    [ "${version_output}" = "${WRANGLER_VERSION}" ] || {
      echo "Wrangler ${WRANGLER_VERSION} verification failed: ${version_output}" >&2
      exit 1
    }
  fi

}

install_pulumi() {
  local system_pulumi
  system_pulumi="/opt/homebrew/Cellar/pulumi/${PULUMI_VERSION}/bin/pulumi"

  if [ -x "${PULUMI_INSTALL_DIR}/bin/pulumi" ]; then
    ensure_symlink "${PULUMI_INSTALL_DIR}/bin/pulumi" "${LOCAL_BIN_DIR}/pulumi"
    return 0
  fi

  if [ "${DRY_RUN}" -eq 1 ]; then
    return 0
  fi

  mkdir -p "${PULUMI_INSTALL_DIR}/bin" "${PULUMI_HOME}"

  if [ -x "${system_pulumi}" ]; then
    cp "${system_pulumi}" "${PULUMI_INSTALL_DIR}/bin/pulumi"
    chmod +x "${PULUMI_INSTALL_DIR}/bin/pulumi"
  else
    local temp_dir archive_name
    temp_dir="$(mktemp -d)"
    archive_name="pulumi-v${PULUMI_VERSION}-${RUNNER_PULUMI_PLATFORM}.tar.gz"
    curl -fsSL "https://get.pulumi.com/releases/sdk/${archive_name}" -o "${temp_dir}/${archive_name}"
    tar -xzf "${temp_dir}/${archive_name}" -C "${temp_dir}"
    cp "${temp_dir}/pulumi/pulumi" "${PULUMI_INSTALL_DIR}/bin/pulumi"
    chmod +x "${PULUMI_INSTALL_DIR}/bin/pulumi"
    rm -rf "${temp_dir}"
  fi

  ensure_symlink "${PULUMI_INSTALL_DIR}/bin/pulumi" "${LOCAL_BIN_DIR}/pulumi"
}

install_aws() {
  local version_output

  if [ -x "${AWS_BIN_PATH}" ]; then
    version_output="$("${AWS_BIN_PATH}" --version 2>&1 || true)"
  else
    version_output=""
  fi

  if [[ "${version_output}" == aws-cli/${AWS_VERSION}\ * ]]; then
    ensure_symlink "${AWS_BIN_PATH}" "${LOCAL_BIN_DIR}/aws"
    return 0
  fi

  if [ "${DRY_RUN}" -eq 1 ]; then
    return 0
  fi

  mkdir -p "${HOST_TOOLS_DIR}/aws-cli"

  if [ "${RUNNER_SERVICE_MANAGER}" = "systemd-user" ]; then
    command -v unzip >/dev/null 2>&1 || { echo "unzip is required to install AWS CLI on Linux" >&2; exit 1; }
    local linux_temp_dir
    linux_temp_dir="$(mktemp -d)"
    trap 'rm -rf "${linux_temp_dir}"' RETURN
    curl -fsSL "${AWS_PACKAGE_URL}" -o "${linux_temp_dir}/awscliv2.zip"
    unzip -q "${linux_temp_dir}/awscliv2.zip" -d "${linux_temp_dir}"
    rm -rf "${AWS_INSTALL_DIR}"
    "${linux_temp_dir}/aws/install" --install-dir "${AWS_INSTALL_DIR}" --bin-dir "${linux_temp_dir}/bin"
    rm -rf "${linux_temp_dir}"
    trap - RETURN
    ensure_symlink "${AWS_BIN_PATH}" "${LOCAL_BIN_DIR}/aws"
    return 0
  fi

  (
    set -euo pipefail

    local temp_dir
    local package_path
    local expanded_path
    local payload_path
    local signature_output
    local backup_path

    temp_dir="$(mktemp -d "${HOST_TOOLS_DIR}/aws-cli/.install-${AWS_VERSION}.XXXXXX")"
    trap 'rm -rf "${temp_dir}"' EXIT
    package_path="${temp_dir}/AWSCLIV2.pkg"
    expanded_path="${temp_dir}/expanded"

    curl -fsSL "${AWS_PACKAGE_URL}" -o "${package_path}"
    signature_output="$(pkgutil --check-signature "${package_path}")"
    if ! printf '%s\n' "${signature_output}" | grep -Fq "Developer ID Installer: AMZN Mobile LLC (94KV3E626L)"; then
      echo "AWS CLI package is not signed by the expected Amazon installer identity" >&2
      exit 1
    fi

    pkgutil --expand-full "${package_path}" "${expanded_path}"
    payload_path="${expanded_path}/aws-cli.pkg/Payload/aws-cli"
    if [ ! -x "${payload_path}/aws" ]; then
      echo "AWS CLI package payload is missing its executable" >&2
      exit 1
    fi

    if [ -e "${AWS_INSTALL_DIR}" ]; then
      backup_path="${AWS_INSTALL_DIR}.invalid-$(date -u +%Y%m%d-%H%M%S)"
      mv "${AWS_INSTALL_DIR}" "${backup_path}"
    fi
    mv "${payload_path}" "${AWS_INSTALL_DIR}"
  )

  version_output="$("${AWS_BIN_PATH}" --version 2>&1 || true)"
  if [[ "${version_output}" != aws-cli/${AWS_VERSION}\ * ]]; then
    echo "AWS CLI ${AWS_VERSION} verification failed: ${version_output}" >&2
    exit 1
  fi

  ensure_symlink "${AWS_BIN_PATH}" "${LOCAL_BIN_DIR}/aws"
}

install_cpulimit() {
  if [ "${RUNNER_SERVICE_MANAGER}" != "launchd" ]; then
    return 0
  fi

  if [ -x "${CPULIMIT_BIN_PATH}" ]; then
    ensure_symlink "${CPULIMIT_BIN_PATH}" "${LOCAL_BIN_DIR}/cpulimit"
    return 0
  fi

  if [ "${DRY_RUN}" -eq 1 ]; then
    return 0
  fi

  command -v make >/dev/null 2>&1 || {
    echo "make is required to install cpulimit on macOS" >&2
    exit 1
  }
  command -v cc >/dev/null 2>&1 || {
    echo "a C compiler is required to install cpulimit on macOS" >&2
    exit 1
  }
  command -v patch >/dev/null 2>&1 || {
    echo "patch is required to install cpulimit on macOS" >&2
    exit 1
  }
  mkdir -p "${HOST_TOOLS_DIR}"

  (
    set -euo pipefail

    local temp_dir
    local archive_path
    local source_dir
    local actual_checksum

    temp_dir="$(mktemp -d "${HOST_TOOLS_DIR}/.cpulimit-${CPULIMIT_VERSION}.XXXXXX")"
    trap 'rm -rf "${temp_dir}"' EXIT
    archive_path="${temp_dir}/cpulimit-${CPULIMIT_VERSION}.tar.gz"
    source_dir="${temp_dir}/cpulimit-${CPULIMIT_VERSION}"

    curl -fsSL \
      "https://github.com/opsengine/cpulimit/archive/refs/tags/v${CPULIMIT_VERSION}.tar.gz" \
      -o "${archive_path}"
    actual_checksum="$(runner_sha256 "${archive_path}" | awk '{print $1}')"
    [ "${actual_checksum}" = "${CPULIMIT_SHA256}" ] || {
      echo "cpulimit ${CPULIMIT_VERSION} checksum mismatch" >&2
      exit 1
    }

    tar -xzf "${archive_path}" -C "${temp_dir}"
    [ -f "${CPULIMIT_MACOS_PATCH_PATH}" ] || {
      echo "cpulimit macOS patch is missing: ${CPULIMIT_MACOS_PATCH_PATH}" >&2
      exit 1
    }
    patch -d "${source_dir}" -p1 -i "${CPULIMIT_MACOS_PATCH_PATH}"
    make -C "${source_dir}/src"
    mkdir -p "${CPULIMIT_INSTALL_DIR}"
    cp "${source_dir}/src/cpulimit" "${CPULIMIT_BIN_PATH}"
    chmod u+x "${CPULIMIT_BIN_PATH}"
  )

  ensure_symlink "${CPULIMIT_BIN_PATH}" "${LOCAL_BIN_DIR}/cpulimit"
}

# Xcode builds compiler tasks a fresh environment, so the cache settings
# cannot come from the job's environment. The runner-local ccache is a wrapper
# that sets them itself; React Native records its path as the compiler.
write_ccache_wrapper() {
  local wrapper_path="${LOCAL_BIN_DIR}/ccache"
  local temp_wrapper_path

  mkdir -p "${LOCAL_BIN_DIR}"
  temp_wrapper_path="$(mktemp "${wrapper_path}.XXXXXX")"
  {
    printf '#!/bin/sh\n'
    # The base directory turns runner-specific absolute paths into relative
    # ones, so a build on one runner hits results compiled on another.
    printf 'export CCACHE_DIR=%q\n' "${CCACHE_STORE_DIR}"
    printf 'export CCACHE_BASEDIR=%q\n' "${ROOT_DIR}"
    printf 'export CCACHE_MAXSIZE=%q\n' "${CCACHE_MAX_SIZE}"
    # Xcode's /usr/bin/clang is a launcher that keeps its timestamp across
    # Xcode updates, so key results on the real compiler's version instead.
    printf "export CCACHE_COMPILERCHECK='%%compiler%% -v'\n"
    printf 'exec %q "$@"\n' "${CCACHE_BIN_PATH}"
  } > "${temp_wrapper_path}"
  chmod 755 "${temp_wrapper_path}"
  # Replaces an older symlink as well as an older wrapper.
  mv -f "${temp_wrapper_path}" "${wrapper_path}"
}

ccache_binary_runs() {
  [ -x "$1" ] && "$1" --version >/dev/null 2>&1
}

install_ccache() {
  local max_size

  if [ "${RUNNER_SERVICE_MANAGER}" != "launchd" ]; then
    return 0
  fi

  if [ "${DRY_RUN}" -eq 1 ]; then
    return 0
  fi

  mkdir -p "${CCACHE_STORE_DIR}"
  # React Native compiles through the wrapper whenever it exists, so a binary
  # that is missing or no longer runs would fail every compile and link.
  # Checked on every provisioning run, not only on first download. The wrapper
  # goes first, so if the repair below fails, builds run uncached rather than
  # failing.
  if ! ccache_binary_runs "${CCACHE_BIN_PATH}"; then
    rm -f "${LOCAL_BIN_DIR}/ccache"
    mkdir -p "${HOST_TOOLS_DIR}"
    (
      set -euo pipefail

      local temp_dir
      local archive_path
      local actual_checksum
      local staged_bin_path

      temp_dir="$(mktemp -d "${HOST_TOOLS_DIR}/.ccache-${CCACHE_VERSION}.XXXXXX")"
      trap 'rm -rf "${temp_dir}"' EXIT
      archive_path="${temp_dir}/ccache-${CCACHE_VERSION}-darwin.tar.gz"
      staged_bin_path="${temp_dir}/ccache-${CCACHE_VERSION}-darwin/ccache"

      curl -fsSL \
        "https://github.com/ccache/ccache/releases/download/v${CCACHE_VERSION}/ccache-${CCACHE_VERSION}-darwin.tar.gz" \
        -o "${archive_path}"
      actual_checksum="$(runner_sha256 "${archive_path}" | awk '{print $1}')"
      [ "${actual_checksum}" = "${CCACHE_DARWIN_SHA256}" ] || {
        echo "ccache ${CCACHE_VERSION} checksum mismatch" >&2
        exit 1
      }

      tar -xzf "${archive_path}" -C "${temp_dir}"
      chmod u+x "${staged_bin_path}"
      ccache_binary_runs "${staged_bin_path}" || {
        echo "ccache ${CCACHE_VERSION} does not run on this host" >&2
        exit 1
      }
      mkdir -p "${CCACHE_INSTALL_DIR}"
      # Staged in this run's own directory, so concurrent installs never share
      # a temporary name; each mv atomically installs an identical binary.
      mv -f "${staged_bin_path}" "${CCACHE_BIN_PATH}"
    ) || return 1
  fi

  # ccache's own parser decides what a size means; an unparseable one would
  # fail every compile, and 0 means unlimited.
  if ! max_size="$(CCACHE_DIR="${CCACHE_STORE_DIR}" CCACHE_MAXSIZE="${CCACHE_MAX_SIZE}" "${CCACHE_BIN_PATH}" --get-config max_size 2>/dev/null)" ||
    [ "${max_size}" = "0" ]; then
    echo "RUNNER_CCACHE_MAX_SIZE must be a nonzero ccache size such as 8G or 512Mi (received '${CCACHE_MAX_SIZE}')" >&2
    exit 1
  fi

  if [ -n "${RUNNER_CCACHE_MAX_SIZE:-}" ] && [ -n "${CCACHE_MAX_SIZE_PATH:-}" ] && [ ! -L "${CCACHE_MAX_SIZE_PATH}" ]; then
    printf '%s\n' "${CCACHE_MAX_SIZE}" > "${CCACHE_MAX_SIZE_PATH}.tmp.$$"
    mv -f "${CCACHE_MAX_SIZE_PATH}.tmp.$$" "${CCACHE_MAX_SIZE_PATH}"
  fi

  write_ccache_wrapper
}

write_manifest() {
  if [ "${DRY_RUN}" -eq 1 ]; then
    return 0
  fi

  mkdir -p "${TOOLS_DIR}"
  manifest_contents > "${MANIFEST_PATH}"
}

if [ "${PRINT_MANIFEST}" -eq 1 ]; then
  manifest_contents
  exit 0
fi

if [ "${PRINT_ENV}" -eq 1 ]; then
  print_env
  exit 0
fi

if [ "${WRITE_ENV}" -eq 1 ]; then
  write_env_files
  exit 0
fi

ensure_directory "${RUNNER_HOME}/Library/Logs"
ensure_directory "${RUNNER_XDG_CONFIG_HOME}"
ensure_directory "${RUNNER_XDG_CACHE_HOME}"
ensure_directory "${RUNNER_XDG_DATA_HOME}"
ensure_directory "${RUNNER_XDG_STATE_HOME}"
ensure_directory "${RUNNER_TMP}"
ensure_directory "${RUNNER_TEMP}"
ensure_directory "${RUNNER_TOOL_CACHE}"
ensure_directory "${LOCAL_BIN_DIR}"
ensure_directory "${PNPM_BIN_DIR}"
ensure_directory "${COREPACK_HOME}"
ensure_directory "${PNPM_TOOLS_BIN_DIR}"
ensure_directory "${PNPM_STORE_DIR}"
ensure_directory "${PULUMI_HOME}"
install_node
install_pnpm
install_wrangler
install_pulumi
install_aws
install_cpulimit
install_ccache
write_manifest
if [ "${DRY_RUN}" -eq 0 ]; then
  write_env_files
fi
