# Actions Runner Fleet

Set up and manage one or more GitHub Actions self-hosted runners on Ubuntu x64,
an Apple-silicon Mac, or Windows x64. The kit supports repository-, organization-, and
enterprise-level runners, multiple GitHub targets, systemd user services on
Linux, launchd services on macOS, per-user scheduled tasks on Windows, a
terminal dashboard, and repeatable host migration. Windows uses PowerShell
counterparts of the shell scripts; see [Windows hosts](#windows-hosts).

This repository is public, but it is designed to contain **no private
credentials**. Runner registration tokens, generated runner credentials,
workspaces, logs, caches, environment snapshots, keychains, and downloaded
tools are never committed.

Autoscaling is the default deployment path. After preparing the kit, edit the
ignored `autoscale.json` for your account and run `./runnerctl autoscale --prepare`.
Slot setup enables and starts the background controller automatically. It starts
at boot on Linux (with login lingering) and Windows, or at login on macOS. See
[automatic scaling](#automatic-runner-and-cpu-scaling) for configuration.

## Set up with a coding agent

Point a coding agent (Claude Code, Codex, Cursor, or similar) at this
repository from the machine that will host the runners:

```text
Set up GitHub Actions self-hosted runners on this machine using
https://github.com/frankleng/actions-runner-fleet. Follow its AGENTS.md.
```

[AGENTS.md](AGENTS.md) walks the agent through host checks, the questions it
must ask you (scope, repositories, labels), GitHub access, an autoscaled
install, and verification. It hands you the few steps that need your password
or an interactive login.

## What gets installed

- GitHub Actions Runner `2.338.2` for Linux x64, macOS arm64, or Windows x64,
  verified by SHA-256; autoscale slots on Linux and macOS then follow newer
  verified releases ([Runner updates](#runner-updates))
- One isolated directory and background service per runner (a lingering systemd
  user service on Linux, a system LaunchDaemon on macOS, or a per-user scheduled
  task on Windows); runner binaries are copy-on-write clones
  of a shared image where the filesystem supports it (XFS/Btrfs reflinks, APFS
  clonefiles) and full copies on NTFS
- A persistent, dashboard-configurable CPU quota per runner (50% of the
  host's available logical CPU capacity by default)
- Background CPU scheduling for Linux runners, allowing interactive services
  to take priority automatically when the host is under contention
- Pinned Node.js `24.19.0` LTS, pnpm `11.20.0`, Wrangler, Pulumi, and AWS CLI
  tooling installed once per host under `host-tools/` and shared by every
  runner, along with a shared Actions tool cache, pnpm store, and npm cache;
  each runner keeps only symlinks, shims, and its own runtime state
- On macOS, pinned ccache `4.14.2` and one host-wide compiler cache shared by
  every runner (see [compiler cache](#compiler-cache-macos))
- A terminal dashboard for status, registration, start, stop, and reconcile
- Log rotation and cleanup for runner and service diagnostics

Supported hosts are **Ubuntu/Linux x86_64**, **Apple-silicon macOS arm64**,
and **Windows x64** (see [Windows hosts](#windows-hosts)). Linux ARM, Windows
ARM, and Intel Macs are not currently supported.

## Requirements

- Ubuntu/Linux using an `x86_64` shell, Apple-silicon macOS using `arm64`, or
  Windows x64 with the built-in Windows PowerShell 5.1
- On Linux, a working systemd user manager. Setup enables login lingering
  automatically so runners start at boot; if that is not permitted for the
  account, it warns and the fallback is `sudo loginctl enable-linger "$USER"`
- On macOS, administrator access during service installation; runners execute
  as the setup account but start at boot and do not require that account to log in
- On Windows, an elevated PowerShell under the runner account to install headless tasks,
  and [Git for Windows](https://git-scm.com/download/win), which `gh auth login`
  and `actions/checkout` need; no desktop login is required after installation
- Network access to GitHub, Node.js, the package registry, Pulumi, and AWS download endpoints
- Node.js and Corepack when building from this source checkout; setup installs pinned pnpm
- Admin access to each GitHub repository, organization, or enterprise that will
  own runners
- About 15 GiB of shared tooling and caches per host, a few GiB of workspace
  per runner, and at least 10 GiB of free headroom

Docker is optional on Linux but required for container actions and service
containers. Xcode, Swift, and CocoaPods are optional on macOS unless workflows
build Apple software. Install them before cutover when your jobs use
`xcodebuild`, `swiftc`, `codesign`, or `pod`. Xcode Command Line Tools are
required to build the pinned macOS CPU limiter during provisioning. The
dashboard also uses `clang` once to build a small local disk-I/O reader.

## Fastest setup: use the latest release

Every push to `main` publishes a release with a kit for each supported host.
Open this repository's **Releases** page and download the kit for your host and
its checksum, for example on Apple-silicon macOS:

- `actions-runner-fleet-kit-macos-arm64-2.338.2.tar.gz`
- `actions-runner-fleet-kit-macos-arm64-2.338.2.tar.gz.sha256`

Ubuntu/Linux x86_64 hosts use the matching `linux-x64` kit. The examples below
use the macOS kit; substitute `linux-x64` and `sha256sum -c` on Linux.

Authenticated GitHub CLI users can download the latest release instead:

```bash
GITHUB_REPOSITORY='YOUR_GITHUB_OWNER/actions-runner-fleet'
mkdir actions-runner-download
cd actions-runner-download
gh release download \
  --repo "$GITHUB_REPOSITORY" \
  --pattern 'actions-runner-fleet-kit-macos-arm64-*.tar.gz*'
shasum -a 256 -c actions-runner-fleet-kit-macos-arm64-2.338.2.tar.gz.sha256
tar -xzf actions-runner-fleet-kit-macos-arm64-2.338.2.tar.gz
mv actions-runner-fleet-kit-macos-arm64-2.338.2 ../actions-runner
cd ../actions-runner
```

Move or rename the extracted directory **before** registering runners. The
local registry records absolute runner-directory paths.

There is no Windows release package yet; on Windows, set up from the source
repository below.

## Setup from the source repository

Clone the repository and prepare the checkout. The correct runner archive is
selected automatically for the current host:

```bash
GITHUB_REPOSITORY='YOUR_GITHUB_OWNER/actions-runner-fleet'
gh repo clone "$GITHUB_REPOSITORY" actions-runner
cd actions-runner
./prepare.sh
```

On Windows, run the same steps in PowerShell with `.\prepare.ps1`:

```powershell
gh repo clone YOUR_GITHUB_OWNER/actions-runner-fleet actions-runner
cd actions-runner
powershell -NoProfile -ExecutionPolicy Bypass -File .\prepare.ps1
```

Replace `YOUR_GITHUB_OWNER` with the GitHub user or organization that owns the
private repository.

`prepare.sh` (or `prepare.ps1`) verifies the host, downloads the pinned official runner archive,
checks its SHA-256, installs the dashboard dependency, and creates ignored
`fleet.tsv` and `autoscale.json` examples. Edit `autoscale.json` and run
`./runnerctl autoscale --prepare` to start the default autoscaled deployment.
The registration instructions below also support manually managed persistent fleets.

## Choose the GitHub registration scope

Decide who should own and be allowed to use each runner **before** editing
`fleet.tsv` or generating a token. GitHub supports three registration scopes:

| Scope | Choose it when | Target URL |
| --- | --- | --- |
| Repository | Exactly one repository should use the runner | `https://github.com/OWNER/REPOSITORY` |
| Organization | Multiple repositories in one organization should share the runner | `https://github.com/ORGANIZATION` |
| Enterprise | Multiple organizations in GitHub Enterprise Cloud should share the runner | `https://github.com/enterprises/ENTERPRISE` |

These are GitHub's three supported ownership scopes. There is no separate
personal-account-wide runner scope; a runner for a personal repository is
repository-scoped.

Use the narrowest scope that covers the intended workflows. Organization scope
is usually the right choice for a fleet shared by several repositories in one
organization. Enterprise scope requires GitHub Enterprise Cloud and an
enterprise owner; after registration, runner-group access determines which
organizations and repositories can use the runner.

This kit therefore defaults to **organization scope**. In guided setup, press
Enter at the scope prompt to accept it. Choose repository or enterprise
explicitly when the runner should have narrower or broader ownership.

Do not guess this choice when preparing a fleet for someone else. Ask: **Should
this runner serve one repository, several repositories in one organization, or
repositories across several organizations?** The registration token must come
from the same scope as the target URL. Moving a runner to another scope later
requires registering it again with a token from the new scope.

GitHub recommends using self-hosted runners only with private repositories,
because workflows from forks of a public repository can run untrusted code on
the runner machine. See
[GitHub's self-hosted runner setup guide](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/add-runners).

## Configure a manually managed persistent fleet

Edit `fleet.tsv`. It is tab-delimited with three columns:

This example shows all three scopes. Keep only the rows for targets you actually
intend to configure.

```text
token-key	GitHub target URL	runner name
MY_ORG	https://github.com/my-organization	mac-arm64-1
MY_ORG	https://github.com/my-organization	mac-arm64-2
MY_REPO	https://github.com/my-user/my-repository	repo-mac-1
MY_ENTERPRISE	https://github.com/enterprises/my-enterprise	enterprise-mac-1
```

Rules:

- Use real tab characters between columns.
- `token-key` must contain only uppercase letters, numbers, and underscores.
- Rows sharing a token key must use the same GitHub URL.
- Every runner name must be unique in the file.
- Runner names may contain letters, numbers, dots, underscores, and hyphens.
- Do not put a token, password, secret, or personal access token in this file.

Each token key becomes an optional environment-variable prefix. For example,
`MY_ORG` maps to `MY_ORG_RUNNER_REGISTRATION_TOKEN`.

The release contains a placeholder `fleet.tsv`; replace every `CHANGE_ME`
value before continuing.

New runners receive GitHub's default `self-hosted`, operating-system, and
architecture labels. To make a runner eligible only for workflows that request
a purpose-specific label, register it without those defaults:

```bash
RUNNER_REGISTRATION_TOKEN='short-lived-token' \
  ./bootstrap.sh \
    --url https://github.com/my-organization \
    --labels macos-build \
    --no-default-labels \
    macos-build-1
```

Those workflows must use `runs-on: macos-build`. Labels can only be set by the
configuration script during initial registration or replacement.

## Generate registration tokens

GitHub runner registration tokens expire after one hour. Generate one from the
same scope selected above immediately before setup:

- Repository runner: repository **Settings → Actions → Runners → New
  self-hosted runner**
- Organization runner: organization **Settings → Actions → Runners → New
  runner → New self-hosted runner**
- Enterprise runner: enterprise **Policies → Actions → Runners → New runner →
  New self-hosted runner**

Select Linux/x64, macOS/ARM64, or Windows/x64 to match the host if GitHub asks
for a platform.
This kit needs only the registration token from that page; do not paste the
displayed installation commands.

## Validate before changing GitHub

Run:

```bash
./restore-fleet.sh --check
./restore-fleet.sh --dry-run
```

The check verifies the supported host/architecture, bundled runner checksum, manifest, the
manager scripts, and disk headroom. The dry run prints every planned runner
directory without registering runners or installing services.

## Install a new fleet

For a fleet whose names do not already exist on GitHub:

```bash
./restore-fleet.sh
```

The script prompts without echoing for one registration token per token key,
registers every target group, provisions tools, installs systemd or launchd services, and
waits for every runner to report `Listening for Jobs`.

On macOS, service installation prompts once for an administrator password so it
can write a root-owned plist to `/Library/LaunchDaemons`. Do not run the whole
setup command with `sudo`: each LaunchDaemon drops privileges to the account
that owns and configured its runner, and then starts at boot without an
interactive sign-in.

To manage runner services without that prompt (for example, from automation),
install the launchd helper once:

```bash
sudo ./install-launchd-helper.sh
```

This installs `launchd-helper.sh` as a root-owned command at
`/usr/local/libexec/actions-runner-fleet/launchd-helper` and adds a sudoers rule
that lets the installing account run only that command without a password.
`svc.sh` and `manage-runners.sh` use it automatically when it is present. The
helper manages only `actions.runner.*` LaunchDaemons. It installs a plist only
when the plist runs the caller's own `runsvc.sh` as the caller with the keys the
service template renders, so it cannot be used to start anything as root.
Remove it with `sudo ./install-launchd-helper.sh --uninstall`.

### macOS code signing: user-domain runners

A LaunchDaemon cannot reach the account's security daemon (`secd`), so
`codesign` fails with `errSecInternalComponent` whenever it must build a
certificate chain from a job keychain (iOS distribution signing, for example).
To sign from job keychains, run the runners as agents in the account's own
launchd domain instead:

```bash
sudo ./install-launchd-helper.sh          # also installs the boot job
./manage-runners.sh set-launchd-domain user
```

The boot job loads the agents at startup, so they still run without a login.
Each agent is limited to the `Background` session, so a GUI login does not start
a second listener. `set-launchd-domain` records the choice in `.launchd-domain`,
which later reconciles keep. It restarts every runner, so run it while they are
idle. `./manage-runners.sh set-launchd-domain system` moves them back.

Prompted entry is recommended because the token is never written to disk or
shell history. For unattended setup, provide variables derived from the token
keys:

```bash
MY_ORG_RUNNER_REGISTRATION_TOKEN='short-lived-token' \
MY_REPO_RUNNER_REGISTRATION_TOKEN='short-lived-token' \
MY_ENTERPRISE_RUNNER_REGISTRATION_TOKEN='short-lived-token' \
  ./restore-fleet.sh
```

Do not save those variables in `.env`, `fleet.tsv`, shell profiles, or Git.

## Move existing runners to a new Mac

1. Prepare and dry-run the new Mac using the steps above.
2. Wait for all jobs on the old Mac to finish.
3. From the old runner-kit directory, stop every tracked runner:

   ```bash
   while IFS=$'\t' read -r name runner_dir; do
     ./manage-runners.sh stop "$name"
   done < runners.tsv
   ```

4. On the new Mac, reuse the same names with explicit replacement:

   ```bash
   ./restore-fleet.sh --replace-existing
   ```

5. Verify all runners and run a representative workflow before deleting the
   old runner directories.

`--replace-existing` invalidates the old registrations. A rollback therefore
requires fresh tokens to register the old directories again. Keep the old
directories until the new fleet is proven.

If you prefer not to replace registrations, delete the stopped runners in
GitHub settings first and run `./restore-fleet.sh` without the replacement
flag.

## Choose where runner directories live

By default, runner directories are created inside the kit directory under
`.runners/`. For example, runner `mac-arm64-1` is installed at
`actions-runner/.runners/mac-arm64-1`. The root `.gitignore` explicitly ignores
this directory and all runner machine state within it.

To choose another location, pass an explicit runner directory to
`manage-runners.sh register`. Existing automation can also set an absolute
prefix before the first fleet registration:

```bash
RUNNER_DIRECTORY_PREFIX='/Volumes/CI/actions-runner' ./restore-fleet.sh
```

That compatibility override creates paths such as
`/Volumes/CI/actions-runner-mac-arm64-1`.

Do not move the kit or runner directories after registration. If they must
move, stop and re-register them so the service definitions and `runners.tsv`
contain the new absolute paths.

## Verify and operate runners

List and inspect runners:

```bash
./runnerctl --cli list
./runnerctl --cli status mac-arm64-1
```

From the fleet-kit directory, open the interactive dashboard:

```bash
./runnerctl
```

The screenshots below use sanitized placeholder runner names, paths, service
identifiers, and process identifiers.

![Sanitized runnerctl dashboard demo](docs/images/runnerctl-dashboard-demo.png)

For a non-interactive snapshot that a model or script can request, use the
Markdown table or raw JSON output:

```bash
./runnerctl stats
./runnerctl stats --json
```

![Sanitized model-friendly runner stats demo](docs/images/runnerctl-stats-demo.png)

The table includes one row per runner and columns for CPU, resident memory,
process count, uptime, disk read/write rates and totals, and network
receive/send rates and totals. Active runners are sampled for about 11 seconds
so both disk and network rates have two observations. Set
`RUNNER_STATS_SAMPLE_MS=0` for an immediate snapshot when rate accuracy is not
needed.

The dashboard refreshes every five seconds and attributes resources to each
runner's service plus its descendant process tree:

- The runner list shows CPU, resident memory, disk read/write rates, network
  receive/send rates, and service uptime for every tracked runner.
- The selected runner's detail pane shows process count, current I/O rates,
  cumulative observed disk bytes read/written, and network bytes
  received/sent.
- CPU can exceed 100% when a runner uses more than one core.
- Totals begin with counters from processes that are alive when the dashboard
  starts, then remain cumulative for that dashboard session. Very short-lived
  processes that start and exit entirely between refreshes cannot be counted.
- Network counters need about 5-10 seconds for the first `nettop` sample and
  dashboard refresh. Per-process network counters are available only on macOS.

Set a different refresh interval in milliseconds, or disable automatic
refresh:

```bash
RUNNER_DASHBOARD_REFRESH_MS=2000 ./runnerctl
RUNNER_DASHBOARD_REFRESH_MS=0 ./runnerctl
```

Useful direct commands are:

```bash
./manage-runners.sh start mac-arm64-1
./manage-runners.sh stop mac-arm64-1
./manage-runners.sh status mac-arm64-1
./manage-runners.sh reconcile mac-arm64-1
./manage-runners.sh reconcile-all
```

### Disk-backed host temporary storage (Linux)

Before running builds, check the host's `/tmp` filesystem:

```bash
./configure-host-temp.sh --check
sudo ./configure-host-temp.sh --apply
```

Run `--apply` only when the check reports memory-backed storage. It masks
the vendor systemd `tmp.mount`, making `/tmp` use the underlying root disk
after the next reboot. It prints the root disk's available space; reserve
enough for build scratch and caches. A tmpfs size limit is not reserved RAM,
but files stored there compete with builds for RAM and swap.

The command leaves the active mount and running services intact. Schedule
the reboot after jobs and other host workloads can stop, and copy any needed
temporary files to persistent storage first: existing tmpfs contents disappear
on reboot. Afterwards, rerun `--check` to confirm the backing filesystem.
Repeated application is safe. Hosts with an explicit `/tmp` entry in
`/etc/fstab`, a symlinked `/tmp`, or a memory-backed root require separate
configuration; the command refuses to change them. It does not rewrite a
local administrator's `tmp.mount` unit.

### Per-runner home and XDG directories

Each runner's `.env` sets `HOME` to the runner's own `home` directory and
points `XDG_CONFIG_HOME`, `XDG_CACHE_HOME`, `XDG_DATA_HOME`, and
`XDG_STATE_HOME` at `home/.config`, `home/.cache`, `home/.local/share`, and
`home/.local/state`. Tools such as wrangler, gh, and pnpm read XDG directories
before `HOME`, so a job that inherited the service account's
`XDG_CONFIG_HOME` would silently use that account's own logins. Run
`./provision-runner-tooling.sh --root <runner> --write-env` to refresh an
existing runner's `.env`; the runner applies it when it next starts.

### Slow worker startup on macOS and Linux

If the listener logs `Job request message sending` followed by
`been cancelled, kill running worker` about 30 seconds after starting a worker,
check host CPU and swap pressure. GitHub can report a disconnect when the
job lease expires minutes later, before any steps run. To give a busy runner
more time for the local handoff, set `GITHUB_ACTIONS_RUNNER_CHANNEL_TIMEOUT=180`
in that runner's `.env` and restart its service while idle. The listener uses
this timeout for both job and cancellation messages. Provisioning preserves
integer values from 30 to 300 seconds. Remove the line and restart to restore
the 30-second default.

### No login-session environment

A systemd user manager on a desktop host also holds the login session's
environment: `SSH_AUTH_SOCK` and `GPG_AGENT_INFO` (agents that sign in as the
account), `DBUS_SESSION_BUS_ADDRESS` (its keyring), `DISPLAY` and
`XAUTHORITY`, and whatever `~/.config/environment.d` adds, such as API keys.
Every job step would inherit them. `runsvc.sh` therefore starts the listener
from an allowlist: `HOME`, `USER`, `LOGNAME`, `SHELL`, `PATH`, locale and `TZ`,
proxy and CA bundle variables, and the kit's `RUNNER_*` and `ACTIONS_RUNNER_*`
settings. `.env` and `.path` supply the rest. The systemd unit also unsets the
session variables with `UnsetEnvironment=`. Give jobs anything else through
workflow `env:` or secrets, not the service manager's environment. This
applies to macOS launchd services too; Windows scheduled tasks use S4U logons,
which have no desktop session.

`.path` keeps the provisioning shell's `PATH` minus every entry inside the
account's home (its `~/.local/bin`, pnpm globals, and the like) and every
relative entry, so jobs never pick up that account's own compilers or
wrappers. A kit checkout inside the home stays usable. `gh`, which
GitHub-hosted images provide, is the one exception: when only a dropped home
entry has it, `--write-env` links it into the runner's `tools/bin`, and removes
that link once the remaining `PATH` provides `gh`. Jobs still run as the
service account, so a job that knows the path to a socket or file under
that account's home can still reach it; only a separate account isolates
that.

Both take effect when a runner's service next starts. An autoscaled slot's
supervisor runs generation after generation without restarting, so to apply
them, stop the autoscale controller, so it hands out no generation meanwhile,
then restart only slots that are idle (`.autoscale-state.json` phase `ready`,
with no `.autoscale-request.json`, `.autoscale-inflight.json`, or `.runner`),
then start the controller again.

### Automatic job temporary cleanup

Managed services set `TMPDIR`, `TMP`, and `TEMP` to the runner's
`tmp/managed-job` directory, keeping tools that honor these variables off
the host `/tmp` filesystem. Synchronous job hooks empty this directory before
and after each job, including hidden files and leftovers from interrupted
jobs. Existing job hooks run after the initial cleanup and before the final
cleanup. Cleanup refuses symlinked roots and does not cross filesystems.
Mounted or unremovable entries produce warnings instead of failing jobs.
Background processes must finish within their job; scratch files are removed
even if a job leaves a daemon running. To remove a previously chained custom
hook, clear its `RUNNER_PREVIOUS_JOB_STARTED_HOOK` or
`RUNNER_PREVIOUS_JOB_COMPLETED_HOOK` entry in the runner's `.env` and restart
the service. Hook paths and environment settings persist across runner upgrades.

Apply updates to existing runners with `./manage-runners.sh reconcile-all`,
which stops, updates, and starts each runner in turn. Run this when jobs are
idle because reconciliation restarts services. A runner is checked before it is
stopped: one the kit refuses to update is skipped while still running, and one
whose update fails part-way is started again on the files it has. Either way
`reconcile-all` lists it and exits non-zero. A persistent runner's own
self-update leaves `bin` as a link to `bin.<version>` inside the runner; kit
files go into that directory, and a `bin` link to anywhere else is refused.
The cleanup owns only `tmp/managed-job`; it does not remove old host `/tmp`
files, other runner temporary files, or shared caches. Tools that hard-code
`/tmp` use the host storage configured above. A single job can still exhaust storage
before it finishes; this prevents accumulation across jobs.

### Leftover job processes (Linux)

Jobs can leave processes running, such as dev servers and build daemons that
detach with `setsid` or a double fork. GitHub's runner kills only the tracked
processes it sees in one snapshot at the end of the job, so a process forked
later survives until the service restarts. On Linux, every job's processes
run in the service's `runner-job` child cgroup (units set `Delegate=yes`),
which a process cannot leave by detaching. After each job, the kit sends
SIGTERM to everything still in it, waits 5 seconds, then kills the rest:

- Autoscale slots run each listener generation in that cgroup and empty it
  after the listener exits, before the next one starts. The unit's journal
  logs `Job process cleanup:` with process names and counts.
- Persistent runners' job hooks move each job's `Runner.Worker` into the
  cgroup. The completed hook stops everything but the worker; the next job's
  started hook removes anything forked after that. Lines go to the job log
  and `_diag/runner-job-cleanup.log`.

The supervisor, launcher, log pruner, and other runners are never in that
cgroup. Arguments and environments are never logged. Setting
`RUNNER_TRACKING_ID` empty does not keep a process past its job. macOS and
Windows have no equivalent yet; there, the runner's own cleanup applies.

### Compiler cache (macOS)

macOS runners get ccache on `PATH` and share one cache under
`host-tools/ccache-store`. Xcode starts compiler tasks with its own
environment, so the runner-local `ccache` is a small wrapper that sets the
cache settings itself before running the pinned binary: `CCACHE_DIR` points at
the shared store, `CCACHE_BASEDIR` at the runner root (so a result compiled on
one runner hits on another), and `CCACHE_MAXSIZE` (default `8G`) is the limit
beyond which ccache evicts the least recently used results. Set
`RUNNER_CCACHE_MAX_SIZE` when provisioning to change it; the validated value is
saved in `host-tools/ccache-max-size` so later reconciles keep it. Results are keyed on
the compiler's `-v` output rather than its file timestamp, so an Xcode update
never reuses objects from the previous compiler.

ccache matches by content, not timestamps, so it survives jobs that delete and
regenerate their native project, which a persistent Xcode DerivedData does
not. Workflows opt in: React Native's Podfile routes the compilers through
ccache only when `pod install` runs with `USE_CCACHE=1`, and its
`ccache-clang.sh` reads `CCACHE_BINARY` from the environment, which Xcode does
not fill from build settings: export `CCACHE_BINARY=$(command -v ccache)`
before `xcodebuild`. Swift sources are not cached.

### Configure runner CPU limits

Runners default to 50% of the logical CPU capacity available to the host
process. CPU quotas use `100%` per logical CPU, so a host with eight available
logical CPUs has an `800%` ceiling and a `400%` default per runner. Linux
applies the quota to the full systemd service cgroup. macOS uses a pinned
`cpulimit` build that monitors the listener and its descendants. Windows
applies a hard cap to the job object that holds the supervisor and every
process it starts. In each case, a workflow and every process it launches
share the same limit.

Runner services run in their own `runners.slice` at systemd's default CPU
weight, the same as `app.slice`. When the host is busy, runners and interactive
services such as T3 Code share CPU time evenly instead of runners yielding to
them, so local work cannot stall CI. Runners still stop at their configured
quota. A service picks up a slice change when it next starts; restart an
autoscale slot only while it is parked, with no listener or job.

In the dashboard, select a runner and press `c` to view or change its limit up
to the host's full available capacity. The change is persisted in the runner
directory for future starts. Linux applies it live; macOS and Windows
supervisors apply it within one second without restarting the listener. The
equivalent command is:

```bash
./manage-runners.sh set-cpu-limit macos-build-1 200
```

CPU quota values are whole-number percentages (`100%` is one logical CPU,
`200%` is two) and cannot exceed the available logical CPU count multiplied by
100. The macOS limiter follows the runner's process tree; a workflow that
explicitly detaches and reparents a process can escape that best-effort cap.

On macOS the limiter enforces any quota below `100% × hw.ncpu` by polling the
process tree and repeatedly stopping and resuming the whole job (`SIGSTOP`/`SIGCONT`).
A quota well below what a build wants stretches every short step, not just
compiles, and `cpulimit` itself burns noticeable CPU polling large build trees.
Steps with fixed deadlines then fail: the listener kills a `Runner.Worker` that
takes over 30 seconds to start (GitHub reports the job with zero steps after its
10-minute start timeout), and Expo's `@ExpoModule` scanner gives up after 5
seconds. Setting the quota to `100% × hw.ncpu` (for example `1000` on a 10-core
Mac) bypasses `cpulimit` completely — no `SIGSTOP`/`SIGCONT` and zero polling
overhead — so give Xcode runners the full host and limit how many heavy jobs run
at once instead of throttling each one.

After setup, confirm each runner is idle/online in GitHub settings and run a
representative workflow for every GitHub target.

### Linux runner memory limits

The service installer puts all runner services managed by the same systemd
user manager in `runners.slice`, so pools under that account share one memory
budget. By default, the kernel starts reclaiming memory and throttling runner
processes at 65% of usable host RAM. The hard cap is 90% of usable host RAM,
and the slice can use up to 2 GiB of swap. If the slice hits the hard cap and
reclaim fails, the kernel can kill a process inside the slice.

Installing or reconciling runner services installs the defaults for the shared
slice. Persistent overrides set with `systemctl --user set-property runners.slice`
take precedence. For example, to change the hard cap for this account:

```bash
systemctl --user set-property runners.slice MemoryMax=60G
```

## Add a single runner without a fleet manifest

For guided setup, omit `--url`. The script defaults to organization scope, then
asks for the organization and its matching registration token. Select
repository or enterprise at the scope prompt to override the default:

```bash
./bootstrap.sh mac-arm64-3
```

For unattended setup, pass an explicit target URL and
`RUNNER_REGISTRATION_TOKEN`. Use `--replace-existing` only when deliberately
moving a same-name runner.

## Automatic runner and CPU scaling

`runnerctl autoscale` manages a pool of **ephemeral runner slots** on Linux,
macOS, or Windows. Each slot has its own provisioned directory and user service. The
controller obtains a fresh GitHub registration when capacity is needed. The
runner accepts one job, finishes it, deregisters itself, and exits. Its local
service then parks until the controller supplies another fresh registration.
Scaling down means withholding replacement registrations; **the controller
never stops or signals a listener to reduce capacity**.

After `./prepare.sh`, copy the public template into ignored local configuration:

```bash
test -f autoscale.json || cp autoscale.example.json autoscale.json
chmod 600 autoscale.json
```

On Windows, `prepare.ps1` creates an owner-only `autoscale.json` with Windows
labels; edit it in place so it keeps its access list.

Edit `target`, `repositories`, `labels`, and `runnerGroupId` to match
your account. Slot names are generated from hardware capacity by default;
you can supply a `runners` list to use specific **new runner names**. The controller refuses
existing persistent runners and never converts, deregisters, or stops them.
For a personal repository, use `"scope": "repository"` and
`"target": "YOUR_USER/YOUR_REPOSITORY"`. For an organization, use
`"scope": "organization"` and `"target": "YOUR_ORGANIZATION"`. The template
uses Linux x64 labels; change them to your workflow's labels on macOS.
`prepare.ps1` writes `self-hosted`, `Windows`, `X64` on Windows.
`runnerGroupId` must be the numeric GitHub runner group ID for the target;
confirm it in your GitHub configuration rather than assuming the example ID.
Every slot in a pool uses the same labels and group.

For an existing machine, `baselineRunners` can list already registered
persistent runners in its local registry. Their active count and busy jobs
count toward the same total limits, and they share the CPU budget. They are
never started, stopped, converted, or deregistered by the controller. For
example, six baseline runners plus ten ephemeral slots provide a total range
of 6–16 without interrupting the existing fleet. The baseline count cannot
exceed `minRunners`; `runners` contains only the additional ephemeral slots.
New deployments use an empty baseline list.

Prepare the local slots and enable the background autoscaler:

```bash
./runnerctl autoscale --prepare
```

This clones the downloaded runner image, provisions shared tooling and local
job hooks, and installs each slot's user service. Once preparation completes, it enables
and starts the background controller, which registers listeners as needed.
Use `--prepare --no-enable` for preparation without activation. Existing matching slots are
left alone, so setup can resume after provisioning additional names. A failed
local provisioning step may require `./runnerctl --cli install-service NAME`
to complete installation. Run the controller as the user that owns these
services. The runner's own in-job updater stays disabled; the controller
updates slots itself between generations (see [Runner updates](#runner-updates)).

Authenticate `gh` for `github.com`, or provide a token through the
`RUNNER_AUTOSCALE_TOKEN` environment variable using your secret manager. For
unattended hosts, prefer a token file: `.autoscale-token` in the kit root, or
the path in `RUNNER_AUTOSCALE_TOKEN_FILE`. It must be a regular file owned by
the controller user with mode `0600`; on Windows, an owner-only access list
replaces the mode (see [Windows hosts](#windows-hosts)). `gh` may store its token in a desktop
keyring that stays locked after reboots or keyring restarts until someone logs
in; the controller keeps using the last token it read from `gh`, but a restarted
controller cannot read a locked keyring. An organization pool needs the
`admin:org` scope; add it with
`gh auth login -h github.com -s admin:org,repo,workflow,read:org`.
Explicit `--dry-run` preview needs **Actions: read** on every selected repository and
**Self-hosted runners: read** for an organization pool, or **Administration:
read** for a repository pool. Default autoscaling needs **Self-hosted runners:
write** or **Administration: write**, respectively, to generate ephemeral
registrations. Organization approval/SSO policies still apply. Short-lived
registration tokens alone cannot monitor queues or create JIT configurations.

### Autoscaler GitHub token

Give the controller a dedicated token in `.autoscale-token` rather than your
`gh` login: re-running `gh auth login` without `-s admin:org` silently removes
the scope the controller needs, and every poll then fails with HTTP 403 while
jobs queue with no runners. `runnerctl health` warns while the controller runs
on `gh auth token` (`autoscaler-personal-token`).

The controller makes exactly these calls (no registration-token endpoint; it
uses JIT configurations):

| Call | Endpoint | Classic PAT scope | Fine-grained permission |
|---|---|---|---|
| List pool runners | `GET /orgs/{org}/actions/runner-groups/{id}/runners` (repository pool: `GET /repos/{owner}/{repo}/actions/runners`) | `admin:org` (repository pool: `repo`) | Organization **Self-hosted runners: read** (repository pool: **Administration: read**) |
| Register a listener | `POST …/actions/runners/generate-jitconfig` | `admin:org` (repository pool: `repo`) | Organization **Self-hosted runners: write** (repository pool: **Administration: write**) |
| Remove an orphan registration | `DELETE …/actions/runners/{id}` | `admin:org` (repository pool: `repo`) | as registration |
| Read the queue | `GET /repos/{owner}/{repo}/actions/runs?status=…` and `…/runs/{id}/jobs` for each repository in `repositories` | `repo` (private repositories) | Repository **Actions: read** on those repositories |

So an organization pool needs either a classic PAT with `admin:org` and `repo`,
or a fine-grained token owned by the organization with **Self-hosted runners:
read and write** plus **Actions: read** on the configured repositories (the
organization may have to approve fine-grained tokens). The token's user must be
an organization owner.

`runnerctl health` reads the same token first. With a fine-grained token, also
grant **Contents: write** on the `.health-github-repo` repository (alert
dispatches) and **Self-hosted runners: read** in every other org whose persistent
runners this kit hosts; a fine-grained token covers one owner, so a kit serving
several orgs needs a classic PAT, or health reports those runners as
`runner-unverified`.

Store it owner-only; the next poll picks it up without a restart:

```bash
umask 077
read -rs -p 'Token: ' token && printf '%s\n' "$token" > .autoscale-token; unset token; echo
chmod 600 .autoscale-token
./runnerctl health --dry-run   # autoscaler-auth and autoscaler-personal-token clear after the next poll
```

On Windows, use the owner-only access list in [Windows hosts](#windows-hosts).

```bash
./runnerctl autoscale --prepare          # Prepare and enable background autoscaling (default)
./runnerctl autoscale --dry-run          # Preview one poll without changes
./runnerctl autoscale --dry-run --watch  # Continuously preview
./runnerctl autoscale                   # Apply continuously in the foreground
./runnerctl autoscale --once            # Apply one poll
./runnerctl autoscale --enable          # Enable/start background autoscaling
./runnerctl autoscale --disable         # Disable controller; current jobs finish
```

Use `--config /path/to/private-config.json` for configuration outside the
checkout. Setup installs a systemd user service on Linux, a launchd agent on
macOS, or a headless boot scheduled task on Windows. It uses that user's `gh` credential store; tokens are never copied
into the generated service definition. A token provided only in a foreground
shell is not inherited by the installed background service. Do not run a
second foreground controller while the background controller is enabled.
Keep tokens out of command lines, service unit files, and configuration files.
Only one preparing/applying controller can run per checkout. Do not manage
the same slots from multiple checkouts. Avoid manual service stops or
`reconcile-all` while jobs are running; those are administrative operations,
not part of the autoscaler's retirement path.

Only explicitly listed repositories are polled. No organization-wide
repository discovery occurs. Every selected repository must have access to
the configured runner group. Enterprise-scoped runners and GitHub Enterprise
Server are not supported by this controller yet.

The template derives capacity from the host. The maximum is the smaller of
one runner per two logical CPUs and one runner per 4 GiB of usable memory,
reserving the larger of 2 GiB or 20% of total RAM for the host. A minimum of
one runner is allowed on small machines. The warm minimum is one quarter of
that maximum (rounded down, at least one). These are sizing heuristics;
explicit numeric bounds remain available for workloads with different needs.
Existing baseline runners raise the effective minimum because they are never
stopped by the autoscaler. An explicit slot list caps automatic capacity at
the number of available slots. Omit `runners` to generate enough
`ci-ephemeral-N` slot names automatically during preparation.
Demand is busy pool members plus matching queued jobs, accounting for
already-idle listeners. The controller inspects jobs in active workflow runs,
including workflows with another job already running. It lists runners from
`runnerGroupId` only, so baseline runners must belong to that group too. Reads
run in parallel and revalidate unchanged pages by ETag; GitHub does not charge
a 304 against the rate limit. When the token has fewer than 500 requests left
in its hour, the controller polls at most once a minute. All requested labels
must match the pool. Counts remain estimates: GitHub's jobs API does not
expose all runner-group and dependency eligibility information, and other
hosts can claim queued jobs first.

| Setting | Default | Meaning |
| --- | --- | --- |
| `minRunners` / `maxRunners` | `auto` / `auto` | Derived from CPU and RAM; numeric values override sizing |
| `intervalSeconds` | 60 | Delay between polls; minimum 15 seconds |
| `cooldownSeconds` | 120 | Accepted for compatibility; ignored. Ephemeral listeners are consumed per job, so growth is never delayed |
| `lowLoad` / `highLoad` | 0.6 / 1.0 | One-minute load average divided by available logical CPUs; on Windows, the busy CPU fraction between polls |
| `dockerMemoryGiB` | 20 | Per Linux Actions job container, plus at most 2 GiB swap |
| `minFreeMemoryPercent` | 10 | Block growth and reduce CPU budget below this available-memory level |
| `cpuBudgetPercent` | 80 | Normal pool CPU budget as a percentage of host CPU capacity |
| `pressureCpuBudgetPercent` | 30 | Pool CPU budget under host pressure |
| `linuxIdleCpuBoostPercent` | 0 | Optional extra percentage points of host CPU for this pool when Linux reports sustained idle time. Whole number from 0 to 20. The normal budget plus this increment cannot exceed 100. |
| `pressureQueueGraceSeconds` | 60 | Under CPU pressure, how long an ordinary queued job waits before it gets a runner anyway |
| `productionBranches` | `["master", "release/candidate-*"]` | Branches whose pushes and manual runs receive priority in monitored repositories. A final `*` matches a prefix. Use `[]` to disable. |
| `minCpuQuotaPercent` / `maxCpuQuotaPercent` | `auto` / 800 | Per-runner quota bounds; 100% means one logical CPU. The automatic floor is an eighth of the host, between 100% and 400%, and never above the ceiling |
| `runnerUpdates` | `auto` | `auto` moves slots to newer verified runner releases; `off` leaves every slot on the runner it has ([Runner updates](#runner-updates)) |
| `runnerVersion` | none | Pin slots to this exact release (for example `"2.338.2"`) instead of the latest; slots never move backwards |

**Production priority.** Each autoscaler uses the run and job data it already
reads. A matching queued release skips the CPU pressure delay. Memory limits,
runner labels, group membership and the maximum pool size still apply. GitHub
chooses which job takes each listener, so a busy pool cannot promise queue
order. The controller never interrupts a running job. Pull requests and runs
from forks get no priority.

When release and ordinary jobs share a host, the controller targets three CPU
shares per release worker and one per ordinary worker. It applies the caps
through the same Linux, macOS and Windows services as normal scaling, including
managed baseline runners. Explicit CPU bounds still apply. During a mixed
workload, the automatic floor for ordinary jobs can drop to one logical CPU.
For example, on a busy 32-CPU host with ten workers and default CPU settings,
one release worker gets up to eight CPUs and the other nine each get 2.66.
These are ceilings, not reservations. Standalone runners outside a managed pool
are unaffected.

The next successful poll restores normal sharing when the release ends. During
API outages the controller forgets assignments after three poll intervals or
when a slot changes registration. Check `productionQueued`, `productionBusy`,
`productionCpuQuotaPercent` and `backgroundCpuQuotaPercent` in
`./runnerctl autoscale --dry-run`. No additional GitHub permissions are needed.

The CPU budget is divided among the runners expected to work: busy ones plus
those about to take queued jobs. Idle warm listeners use no CPU, so they do not
shrink anyone's quota. Under pressure, the controller divides the reduced
budget the same way and holds growth back: a newly queued job waits up to
`pressureQueueGraceSeconds` for the host to recover, then gets a runner anyway,
because contention only slows a job while a job with no runner never starts.
Low memory still blocks growth outright. It leaves pressure, restoring the normal budget
and growth, below the low load threshold when memory is available. Between
thresholds, it retains the previous pressure state, so a host that was not
under pressure keeps growing. The warm minimum still applies under CPU pressure. Below the memory reserve,
even warm replacements wait until memory recovers. The controller checks available
memory after polling GitHub and before each registration. Active jobs continue.
A minimum per-runner quota can make the total exceed the pool budget; these
are policy targets, not an aggregate cgroup limit. On a 16-CPU host with 16
busy runners, the budget alone would allow each 80% of one CPU normally and 30%
under pressure; the automatic floor raises both to 200%.

**Using idle CPUs on a shared Linux host.** A high load average can coexist
with idle CPUs when several jobs hit their cgroup quotas. If you see both in
the same intervals, try `"linuxIdleCpuBoostPercent": 20` in one pool's private
configuration. On a 32-CPU machine with four busy runners and budgets of 40%
normally and 30% under pressure, this raises each ceiling from 3.2 to 4.8
CPUs normally and from 2.4 to 4 under pressure. The runner count, queue grace
period, release priority and per-runner quota bounds stay in force.

The controller measures idle and I/O wait time from consecutive `/proc/stat`
samples. A boost of N points starts at 20 + 2N percent idle and ends below
20 + N percent idle. For 20 points those thresholds are 60% and 40%. It also
ends at 5% I/O wait or when available memory falls below the larger of 20% and
twice `minFreeMemoryPercent`. The first sample, missing or stale counters and
a controller with fewer CPUs than the host all use the original budgets.
Check `idleCpuPercent`, `ioWaitPercent` and `cpuBoostPercent` over several polls
with `./runnerctl autoscale --dry-run --watch`. Set the increment to 0 to
disable it. Each pool measures the same host independently, so enabling
several pools can spend the same idle capacity before the next poll.

Retirement happens at job completion, not on a timer. A runner already
listening for its first job remains available until it gets and finishes that
job, even if demand falls meanwhile. It is never killed based on an idle
snapshot. Parked services are small local supervisors with no job listener or
active GitHub registration. Minimum capacity is replenished at the next
successful poll with enough memory, so a short gap after simultaneous completions is expected.

Linux CPU quotas cover service processes and their children. The applying Linux
controller checks the local Docker daemon every five seconds, independently of
GitHub polling. It limits running Actions job containers whose /__w mount is
the exact _work directory of a configured runner. Stricter workflow limits
remain in force. Containers can run briefly before the first check. For a limit
at creation, also set the workflow's container options. The controller needs
the Docker CLI and access to /var/run/docker.sock. It skips hosts without
that socket. Independent services, remote daemons and containers without the
workspace mount are outside this policy. Size pool concurrency separately. macOS uses the
kit's existing process CPU limiter, which is best effort. Windows job object
caps cover every process the service starts. Load average includes
waiting work, and free-memory measurements are conservative. Tune thresholds
after observing your host. Polling costs grow with repositories and active
runs.

The controller reads local handoff, in-flight, and completion state to track
slot lifecycles. A missing or stale GitHub runner row never authorizes process
termination. Local host monitoring and CPU adjustments run before GitHub requests and continue
even when GitHub authentication or queue monitoring fails. API failures leave
runner counts alone; local
operation failures can leave earlier operations in that poll applied. Failed
listeners are parked as blocked and their consumed credentials are never
replayed, including after a supervisor restart. When a blocked supervisor has
no pending request, reservation or maintenance operation and GitHub lists no
registration for it, the controller can start a spare slot within the configured
maximum. The blocked slot stays parked for recovery. An ambiguous registration
request leaves a reservation requiring local recovery; definite HTTP
rejections permit a fresh attempt on a later poll. Inspect local `_diag` logs and lifecycle files,
confirm no job/listener remains, and resolve any orphan GitHub registration
before removing failed-generation state. Never remove an in-flight file or
worker lock while its process is alive.

Output contains aggregate counts and host load only. It omits account,
repository, runner, and job names, credentials, and raw error responses. JIT
credentials are validated for target, name, ephemeral mode, and allowed file
paths, then handed to the local service through owner-only files. Neither the
controller's token nor JIT credentials appear in listener arguments or the
service environment. `autoscale.json` and `.autoscale*` state are ignored by
Git and rejected by the security audit and package builder. The public package
contains only the example configuration and program source. Slots reuse
local tooling/workspaces; ephemeral registration does not make a new VM or
create a security boundary between jobs sharing an OS account.

Ctrl-C exits the controller while current jobs finish normally. It leaves
current quotas and parked services in place. The service restarts after controller failures. Kernel-owned locks release
automatically when their controller or worker exits. Interrupted generations
remain protected against credential replay.

### Several organizations on one host

One checkout runs one controller for one `target`: the controller unit name,
lock, token file, health and update state, slot registry, and tool cache are
all keyed to the kit root. To autoscale a second organization or repository on
the same host, give it its own checkout instead of a second config here:

```bash
git clone /path/to/first/checkout /path/to/actions-runner-OTHER   # or gh repo clone
cd /path/to/actions-runner-OTHER
./prepare.sh
# Edit autoscale.json: its own target, repositories, labels, runnerGroupId,
# and a `runners` list of names unique on this host.
(umask 077; cp /path/to/first/checkout/.autoscale-token .)   # when the token covers both owners
./runnerctl autoscale --prepare
./runnerctl health --install
```

Each checkout gets its own `runnerctl-autoscale-<hash>` controller, slot
services named `actions.runner.<owner>.<name>`, and caches. Installing them runs
only `systemctl --user daemon-reload`; existing runners are not restarted. The
controllers size and throttle independently, so keep the sum of their maximums
within what the host can carry. Pools on the same account share an OS user, so
this separates scheduling and caches, not security: jobs in every pool can read
the other checkouts and their token files.

API references: [workflow runs](https://docs.github.com/en/rest/actions/workflow-runs),
[workflow jobs](https://docs.github.com/en/rest/actions/workflow-jobs), and
[JIT runner configuration](https://docs.github.com/en/rest/actions/self-hosted-runners#create-configuration-for-a-just-in-time-runner-for-an-organization).

### Runner updates

GitHub deprecates old runner versions and then refuses their listeners
(`Runner version vX is deprecated and cannot receive messages`). The pinned
version in `platform.sh` and `platform.ps1` is only the bootstrap version for
fresh installs; the background controller keeps autoscale slots current:

- **Discovery.** Every four hours, and at once (at most every 15 minutes) when a
  slot's listener reports the deprecation error, the controller asks
  `GET /repos/actions/runner/releases/latest` with the same token it polls
  with. The ETag makes an unchanged answer free of rate limit. Drafts and
  prereleases are ignored. With `runnerVersion` it asks for that tag instead.
- **Verification.** It downloads the platform archive from
  `https://github.com/actions/runner/releases/download/...` (the URL is built
  from the version, never taken from the API) and trusts it only when its
  SHA-256 equals both the release-notes checksum
  (`<!-- BEGIN SHA linux-x64 -->…`) and the asset's `digest`. A missing or
  mismatched checksum refuses the release: nothing is extracted, slots keep
  their version, and `runnerctl health` reports `runner-update-refused`.
  Unacceptable published metadata or contents stay refused until the release
  changes. A download that does not match the published checksums is retried
  every 15 minutes with a fresh request (no ETag). A refusal applies only to
  that release: the current target is always repaired from its recorded
  checksum when its image goes missing or bad.
- **Image.** A verified archive is kept beside the bootstrap one and extracted
  to `actions-runner-<platform>-<version>.image` through a staging directory
  and one rename, like `manage-runners.sh`. An image is refused unless every
  entry is a file, a directory, or a relative symlink whose fully resolved real
  path is a file inside it (2.338.2 ships six such links: `npm`, `npx` and
  `corepack`); directory links and links that leave it or dangle are refused.
  Kit files replace a link at their destination instead of writing through it.
  Validation reads only regular files (opened without following links or
  blocking), so a FIFO or device fails it at once, and its subprocesses have
  timeouts. An image is trusted only as the one this code built from the
  verified archive: the update state records its directory identity, and any
  other image at that path (built elsewhere, replaced, or edited into failing
  the checks) is not ready. A target whose image is missing, holds another
  version, or fails these checks is moved aside and rebuilt from an archive verified against its recorded
  checksum (a damaged local archive is downloaded again), even when the release
  check answers 304; a local problem never becomes a sticky refusal. The target version is recorded in
  the private `.autoscale-runner-update.json` (mode `0600`, ignored by Git, the
  security audit, and the package builder like other `.autoscale*` state).
- **Slot roll.** A slot takes the new files only between generations: no
  handoff, credentials, listener, or job. Idle slots update a few per poll, and
  any outdated slot updates right before its next registration. A poll stops
  updating after two updates fail before their commit point (the journal, below),
  a slot whose update failed waits five minutes and goes after the others, and a slot that is skipped leaves its start to the next one. Only the
  archive's entries move (`bin/`, `externals/`, `config.sh`, `run.sh`,
  `run-helper.*`, `safe_sleep.sh`); the kit's overlay is laid onto the new
  `bin/` first, and the staged copy itself passes the image checks before
  anything is swapped. The same check runs again on the installed entries after
  the swap, whether fresh or resumed from the journal, while the old files are
  still kept; a failure puts them back (a journaled, resumable rollback), and `env.sh`, `svc.sh`, `runsvc.sh`, `.autoscale*` lifecycle
  files, job hooks, tools, `_work`, `_diag`, `.env` and `.path` stay. New files
  are staged inside the slot; the journal `.autoscale-update.json` is the commit
  point. A crash before it leaves the old version; after it, the next poll rolls
  forward. A journal that cannot be completed keeps the slot out of service
  (`slot-update-interrupted`), and the worker never starts a listener while it
  exists. Once no runner directory uses an older version, its image and
  downloaded archive are deleted; the target, anything newer, and the
  bootstrap version stay, and pruning never overlaps a release check.
- **No wasted registrations.** After GitHub refuses a version, the controller
  registers no slot still on it.

Set `"runnerUpdates": "off"` to stop all of this, or `"runnerVersion":
"2.338.2"` to hold slots on one release; the next poll applies either. Updated
worker scripts take effect when a slot's supervisor next restarts.

Windows slots stay on the version pinned in `platform.ps1`: each slot's
supervisor runs `node.exe` from the slot's own `externals`, which Windows will
not rename while it runs. To move Windows slots, bump `$RunnerVersion` and
`$RunnerArchiveSha256` (verified against both release checksums), run
`.\prepare.ps1`, and recreate the slots while idle. The controller still stops
registering slots on a version GitHub refuses, and health reports them.

#### Recovering from a deprecated runner version

When GitHub deprecates the running version, every listener exits with the error
above and its slot parks as blocked (`Autoscale slot blocked; inspect local
runner diagnostics. No generation will be replayed.`). The controller recovers
such a slot by itself only when the slot's own files prove that cause: it is
blocked with its consumed handoff and nothing newer, exactly one listener log
and no job log started after the handoff, that log reports the deprecation of
the version on disk, and it shows no job message. Once a verified newer
runner is ready, it removes the orphan registration if GitHub lists it as
offline and idle under the same id (none listed counts as removed), stops the
parked supervisor, confirms its lock is free, writes `.autoscale-recovery.json`
(the registration id and a hash of the handoff), deletes the dead credentials
and then the handoff, and marks the slot ready. A crash in between is finished
from that journal on the next poll, but only for files that provably belong to
that generation; a newer handoff, generation, credentials, roll or running
phase leaves everything in place for manual recovery. Then it updates the
slot's files and lets it take a fresh JIT registration. Credentials are never replayed. Every other blocked slot,
including one whose listener had started a job when it was refused, stays
blocked for the manual steps under [Troubleshooting](#troubleshooting), unless
a deleted registration (below) or a [host restart](#troubleshooting) explains it.

```bash
cat .autoscale-runner-update.json   # target, refusal, or error; never a token
./runnerctl health --dry-run        # slot-blocked details name deprecated slots
journalctl --user -u 'runnerctl-autoscale-*' -n 50 --no-pager | grep -i runner
```

#### Recovering from a deleted registration

GitHub deletes the registration of a runner that stops answering, as when the
host runs out of memory; an administrator can delete one too. The listener then exits with `Failed to create a
session. The runner registration has been deleted from the server` and its slot
parks as blocked. The controller recovers it by itself when the slot is blocked
with its consumed handoff and nothing newer, and the one listener log started
since that handoff holds this refusal. It does not matter whether a job was
running: GitHub has already given that job up, and the slot parks only after
the listener has exited. Re-run the lost job from GitHub if you still need it.

The recovery is the one described above, without waiting for a runner update:
a registration GitHub still lists online or busy keeps the slot blocked, a
leftover one that is offline and idle is removed, and credentials are never
replayed. A slot is recycled only once its registration is 5 minutes old, so
repeated deletions cannot turn into a tight registration loop. If it keeps
happening, look for out-of-memory kills first (`journalctl --user | grep -i
oom` on Linux) and for someone or something removing runners at GitHub. If
memory is short, lower `maxRunners` or the
[memory limits](#linux-runner-memory-limits).

## Health alerts

`runnerctl health` checks every registered runner, every autoscale slot, and
the autoscale controller. It looks for:

- services that are not active
- service units with unfilled `{{...}}` placeholders, which fail at boot with `status=217/USER`
- slots parked as blocked, or holding an unresolved registration reservation
- a runner update that was interrupted mid-roll (`slot-update-interrupted`), a
  release refused by checksum verification (`runner-update-refused`), release
  checks or downloads that keep failing (`runner-update-failing`), and slots
  refused for a deprecated runner with no verified update ready
  (`runner-deprecated`, on the shorter autoscaler threshold)
- persistent runners that are offline or unregistered at GitHub
- a stopped autoscale controller
- a running controller whose GitHub calls fail authentication (HTTP 401/403) or
  that has no usable token (`autoscaler-auth`)
- jobs queued for the controller's target while none of its runners is online
  (`autoscaler-starved`)
- a running controller that stopped reporting polls (`autoscaler-stale`)
- a controller using a personal `gh` login instead of a dedicated token
  (`autoscaler-personal-token`, a warning on the normal threshold)

The controller records what it saw in the private `.autoscale-health.json`
(mode `0600`, or the owner-only access list on Windows): last successful GitHub
call, the current authentication outage and since when (rate-limit pauses and
network errors in between neither end nor restart it), the latest error kind and
HTTP status, token source (`env`, `file` or `gh`, never the value), and queued
versus online counts. It rewrites the file when that changes, otherwise once a
minute.

```bash
./runnerctl health --dry-run   # print current problems; send and save nothing
./runnerctl health --install   # every 5 minutes: systemd user timer (Linux) or scheduled task (Windows)
./runnerctl health --uninstall
```

A problem alerts only after it has persisted past the threshold (default 30
minutes; override with `--threshold-minutes`). `autoscaler-auth`,
`autoscaler-starved` and `autoscaler-stale` use a shorter threshold (default 10
minutes; override with `--autoscale-threshold-minutes`), counted from when the
controller first saw the condition; an outage that recovers and recurs is a
new problem with a new clock. Each incident alerts once. A new overdue problem
alerts again. When every alerted problem has cleared, the org gets a resolution
and the incident resets, even if newer problems are still under their threshold
(they alert on their own later). When some alerted problems clear while others
stay, an `open` update reports what recovered. Recovery needs evidence: while
the controller is hung or stopped, or GitHub reads fail, an alerted
`autoscaler-*` problem stays open instead of counting as resolved. Failed deliveries retry on the next run, and incident state
lives in the private `.health-state.json`. Configure one or both targets:

- **GitHub issues (recommended).** Put `OWNER/REPO` in `.health-github-repo` (or
  `RUNNER_HEALTH_GITHUB_REPO`). The check sends a `repository_dispatch` with event
  `runner-health` and `client_payload` `{ host, action: open|resolve, title, body }`.
  The payload also carries `org`: each GitHub org is a separate incident with its own
  state, so a workflow in that repo should open, comment on, and close one issue per
  org and host (for example labelled `org:<org>`).
  Open the issues from the workflow (as `github-actions[bot]`), not from the host:
  GitHub never notifies you about your own actions, so self-opened issues send no
  email. Run that workflow on GitHub-hosted runners, because the fleet may be the
  thing that is broken. Use a private repo; issues name runners and orgs.
- **Webhook.** A JSON `POST` with `host`, `kit`, `summary`, `problems`, `title`
  and `markdown`, sent to `RUNNER_HEALTH_WEBHOOK_URL` or the private file
  `.health-webhook` (a regular file owned by you, mode `0600`, or owner-only on
  Windows).

GitHub status checks reuse the autoscaler's token sources:
`RUNNER_AUTOSCALE_TOKEN`, `.autoscale-token`, or `gh auth token`. `--install`
records your current `HOME` and `PATH` in the unit so that `gh` resolves under
systemd. The JSON output's `githubChecked: false` means no token was available.

## Security model

The root `.gitignore` ignores everything by default and allowlists only source
files. In particular, Git never tracks:

- `.credentials`, `.credentials_rsaparams`, `.runner`, `.env`, or `.path`
- `.runners/`, including every default runner installation
- `runners.tsv`, the local `fleet.tsv`, `autoscale.json`, or `.autoscale*` lifecycle files
- `_work`, `_diag`, downloaded tools, runner binaries, or archives
- Signing certificates, provisioning profiles, private keys, or packages

Before committing or publishing changes, run:

```bash
./security-audit.sh
git diff --cached --check
git status --short
```

The audit checks tracked paths and blobs for runner state, credential-bearing
file types, private keys, common GitHub/AWS/Slack/Stripe token formats, and the
current machine's home path. It reports filenames rather than printing
matching secret values.

GitHub Actions stores generated runner credentials inside each registered
runner directory. Those files are machine state, not portable configuration.
Always register fresh runners on the destination machine.

## Build a transfer archive

After `./prepare.sh`, build a public distributable with placeholder configuration:

```bash
./build-portable-package.sh
```

For a private host migration, explicitly include your local fleet manifest.
This archive contains your target URLs and runner names; keep it private:

```bash
RUNNER_FLEET_PATH='./fleet.tsv' \
  ./build-portable-package.sh
```

The builder:

1. Verifies the official runner archive checksum.
2. Includes only the manager, dashboard, overlay, README, sanitized demo
   images, and selected fleet manifest.
3. Creates an empty runtime `runners.tsv`.
4. Rejects live credentials, registrations, workspaces, logs, environment
   files, host-downloaded tools, and source-home paths.
5. Writes a `.tar.gz` and matching `.sha256` under `dist/`.

## Releases

`.github/workflows/release.yml` builds and tests the `linux-x64` and
`macos-arm64` kits on GitHub-hosted runners for every pull request and every
push to `main`. On `main` it then tags the next version and publishes a release
with both kits, their checksums, and the commit list since the previous release.

Each release bumps the patch version. To bump the minor or major version
instead, add a trailer to any commit in the push:

```text
Release-Bump: minor
```

`runnerctl-app/package.json` keeps its own version; CI does not rewrite it.

## Windows hosts

Windows x64 hosts use PowerShell counterparts of the shell scripts. They run
on the built-in Windows PowerShell 5.1 without Git Bash or WSL. Installing or
reinstalling tasks requires an elevated PowerShell under the runner account.
In PowerShell, `.\runnerctl` resolves to `runnerctl.ps1`, so the
`./runnerctl` commands in this README work unchanged.

| Linux/macOS | Windows |
| --- | --- |
| `./prepare.sh` | `.\prepare.ps1` |
| `./manage-runners.sh` | `.\manage-runners.ps1` (same subcommands and `runners.tsv`) |
| `./provision-runner-tooling.sh` | `.\provision-runner-tooling.ps1 -Root DIR` |
| `svc.sh` (systemd/launchd) | `svc.ps1`, a scheduled task in `\actions-runner-fleet\` |
| `runsvc.sh` | `runsvc.ps1` supervisor |
| `job-hooks/*.sh` | `job-hooks\*.ps1` |

Set up an autoscaled Windows pool from an elevated PowerShell under the runner account:

```powershell
winget install --id Git.Git -e   # then open a new terminal so PATH includes Git
gh auth login -h github.com -s admin:org,repo,workflow,read:org
.\prepare.ps1                     # runner zip, Node.js, dashboard dependency, autoscale.json
# Edit autoscale.json: target, repositories, runners, runnerGroupId
.\runnerctl autoscale --dry-run   # read-only check of authentication and queues
.\runnerctl autoscale --prepare   # provision slots and start the controller task
.\runnerctl stats
```

Windows jobs then use `runs-on: [self-hosted, Windows, X64]`. Find the runner
group ID with `gh api /orgs/ORGANIZATION/actions/runner-groups`; the Default
group is usually `1`.

Run scripts with `powershell -ExecutionPolicy Bypass -File SCRIPT` if the
local execution policy blocks unsigned scripts. Behaviour on Windows:

- **Services** are headless scheduled tasks that start at boot under the
  runner account using S4U logon, with no stored password. They run in session
  0 through `conhost --headless`, including when nobody is signed in. The autoscale
  controller and the `runnerctl health --install` check (every 5 minutes) are
  tasks in the same folder and also run headlessly. S4U does not supply Windows
  network credentials or access to user-encrypted files; tools must authenticate
  HTTPS requests themselves. Check GitHub authentication in the task context;
  use the owner-only `.autoscale-token` fallback below if the credential store
  is unavailable. Administrator accounts can receive an administrator token in
  this noninteractive context even with `RunLevel Limited`; use a dedicated
  account when runner jobs should have fewer host permissions.
  To migrate existing runners, let active jobs finish, stop each idle runner,
  reconcile it with `.\manage-runners.ps1 reconcile NAME`, and start it again.
  Reinstall the controller with `.\runnerctl autoscale --enable` and any health
  timer with `.\runnerctl health --install`. All new and reinstalled tasks use
  headless logon; there is no login-only runner mode.
- **Dashboard** opens in a PowerShell window at sign-in. `prepare.ps1` installs
  the current user's `Runner Fleet Dashboard` Startup shortcut. Run
  `.\install-dashboard-startup.ps1` to install or refresh it separately; remove
  the shortcut from `shell:startup` to disable it. To add, reinstall, or stop
  headless runners under an administrator account, launch the dashboard from
  an elevated PowerShell so it can manage their tasks and processes.
- **Supervision** mirrors the systemd unit. `runsvc.ps1` places itself and
  everything it starts in a kill-on-close job object. It restarts the listener
  5 seconds after any exit and waits for `update.finished` after a
  self-update. A stop request reaches the listener as Ctrl+C on its own
  console; after 30 seconds (`RUNNER_STOP_GRACE_SECONDS`) the supervisor is
  ended and the job ends every remaining process.
- **CPU limits** are hard caps on that job object (`100%` = one logical CPU).
  The supervisor rereads `.cpu-quota` every second, so changes apply without a
  restart. It publishes the enforced rate, which `svc.ps1 status` reports as
  `Live CPU quota`; the autoscaler verifies it as it does a cgroup on Linux.
- **Stats** come from `Win32_Process`. CPU is averaged over each process's
  lifetime, like `ps`. Disk columns use per-process I/O counters, which also
  include network and device transfers. Per-process network rates are not
  available, as on Linux.
- **Autoscale load** has no load average on Windows. The controller uses the
  busy fraction of all logical CPUs between polls instead, so `highLoad: 1`
  means fully saturated. Free memory is Windows' available physical memory.
- **Private files** replace mode `0600` with an access list. It must allow
  only this user, SYSTEM, and Administrators. `prepare.ps1` restricts
  `autoscale.json` and `.runners\`, and each runner directory gets a protected
  owner-only list before the runner is copied in, which removes any existing
  grants to other accounts. Reconcile refuses a runner directory that other
  users can read. Create a token file the same way:

  ```powershell
  # Restrict the empty file first so the token is never readable by others.
  New-Item .autoscale-token -ItemType File | Out-Null
  icacls .autoscale-token /inheritance:r /grant:r "*$([Security.Principal.WindowsIdentity]::GetCurrent().User.Value):F" "*S-1-5-18:F" "*S-1-5-32-544:F"
  $token = Read-Host 'GitHub token' -AsSecureString
  [IO.File]::WriteAllText("$PWD\.autoscale-token", [Net.NetworkCredential]::new('', $token).Password)
  ```
- **Credentials:** JIT handoffs write the runner's RSA key with DPAPI, which
  the Windows runner requires. Runner directories are full copies of the
  runner image, because NTFS has no copy-on-write clones.
- **Symlinks:** grant the runner account **Create symbolic links** in
  `secpol.msc` under Local Policies → User Rights Assignment, then restart its
  tasks. Verify `whoami /priv` in a job includes `SeCreateSymbolicLinkPrivilege`;
  Disabled is fine. This also supports extractors such as 7-Zip that require
  the privilege. Developer Mode can help tools that opt into unprivileged
  symlinks. Enable it from an elevated PowerShell and reprovision each runner
  to set `core.symlinks=true` through the runner's `.env`:

  ```powershell
  reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock /t REG_DWORD /f /v AllowDevelopmentWithoutDevLicense /d 1
  ```
- **Tool shims:** each tool in `tools\bin` has a `.cmd` shim for PowerShell and
  cmd, plus an extensionless `sh` launcher. Git Bash ignores PATHEXT, so
  `shell: bash` steps use the launcher.
- **Labels:** `prepare.ps1` writes `self-hosted`, `Windows`, `X64` into a new
  `autoscale.json`.

`bootstrap.sh`, `restore-fleet.sh`, `build-portable-package.sh`, and
`configure-host-temp.sh` have no Windows versions yet. On Windows, use
`manage-runners.ps1 register` or autoscaling instead. `security-audit.sh` runs
in Git Bash, which Git for Windows installs.

## Linux hosts shared by multiple pools

Use this optional mode on 32-thread Linux hosts with systemd user services,
cgroup v2, PSI, Python 3.11+, and the local Docker daemon. Each existing kit
retains its own GitHub scope, token source, group and repository allowlist.
Only the local admission service sees the combined workload. Run the service
and runners as the same user. This is a scheduling mechanism for trusted
runners. Separate untrusted code and secrets using isolated hosts.

Keep a private profile outside the checkout, for example
`~/.config/runnerctl/profile.json` with mode 0600. The following example uses
two previously prepared ephemeral slots. Replace the root, target, names and
disk path. Include every participating pool in a single profile.

```json
{
  "disk": "/",
  "budget": 42,
  "reserve": 16,
  "emergency": 3.5,
  "roles": {
    "general": {"priority": 3, "cpu": 4, "ram": 9, "high": 14, "max": 22,
                "jobRam": {"metadata": 2}, "jobCpu": {"metadata": 1}},
    "deploy": {"priority": 1, "cpu": 4, "ram": 6, "high": 10, "max": 18,
               "labels": ["release-linux", "docker"], "dockerGiB": 12}
  },
  "priorities": {"recovery": 0},
  "pools": [
    {"root": "/opt/runner-kit", "target": "example-org", "interval": 20,
     "slots": {"ci-1": "general", "ci-2": "deploy"}}
  ]
}
```

From a stable kit directory run a preview, inspect the poll counts, then apply.

```bash
python3 -B linux/install.py ~/.config/runnerctl/profile.json
python3 -B linux/install.py ~/.config/runnerctl/profile.json --apply
systemctl --user status runnerctl-admission
journalctl --user -u runnerctl-admission --since today
systemctl --user list-timers 'runnerctl-health-*'
```

The installer uses the prepared kits' Node 24 runtimes and user units. It
writes per-controller configs under `~/.config/runnerctl` and systemd drop-ins
named `80-admission.conf`. It restarts the controllers, leaving runner services
and their active jobs running. The original autoscale.json stays in place.
Use the installer preview for the effective profile. The old kit's standalone
CLI still reads its original config. Do not start another controller.
Health timers run every five minutes. When no alert destination file exists,
`health --journal` reports warnings locally and returns failure for errors.

Fixed warm pools check runner registrations and skip repository queue scans.
Their queue and production counts are `null` in controller reports. Health
checks flag a pool with no online listeners even when queue depth is unknown.
Use the admission journal for local waits. Linux warm pools exclude jobs parked
at the admission hook from CPU sharing while the coordinator heartbeat is fresh
(under five seconds). They still count as busy for scheduling and health. Without
this heartbeat all busy jobs share CPU. Dynamic pools still scan the queue.

Each slot stays warm. Its `labels` replace the pool labels at the next JIT
registration. Omit generic labels for dedicated work. Verify the labels online
in GitHub before switching workflows. A listener consumes one job, then the
normal controller replenishes it. Existing listeners keep their labels until
consumed. Never rotate a busy registration to change its labels.

Set memory values in GiB. Set the CI budget to physical RAM less the OS and
development reserve and emergency margin. The coordinator charges each job
the larger of its reservation and observed resident use, and checks remaining
growth against MemAvailable. This accounts for unrelated processes and
reclaimable cache. It checks disk, CPU idle time, swap writes and memory and I/O
pressure. A role can use `jobRam` to lower its reservation for specific
`GITHUB_JOB` IDs with measured lower peaks. Each value is an integer from 1
through the role's `ram`. Unknown jobs retain the full reservation and all jobs
keep their original memory limits. A job that grows above its reservation is
charged at its observed usage. The CPU admission budget is 24 logical CPUs
with a burst to 28 when at least half the CPU is idle and pressure is low.
For jobs with low measured CPU use, `jobCpu` can reserve between 1 and the
role's `cpu` logical CPUs. This changes admission accounting only. The slot
retains its CPU quota. Lower priority jobs leave four logical CPUs and 8 GiB
for releases. Priority 0 covers main,
master, tags and release candidates. Priorities 1 through 4 cover deployment,
short jobs, normal builds and background work. Optional job ID overrides can
raise priority. The service never interrupts running jobs to grant a request.
Once a job has waited five minutes, smaller jobs can still start if they
fit now and leave enough CPU and memory for that job after earlier work
finishes. Earlier work includes jobs started during the five-minute grace
period and older requests that ranked ahead when granted. Waiting in the job-start hook
counts against the workflow timeout.

The service enforces CPU weights and soft and hard memory limits per unit.
The controller enforces CPU quotas and watches Docker job containers with a
matching workspace mount. Set CPU, RAM and swap limits in workflow container
options too, including service containers. Docker runs outside the worker
cgroup. The host budget is an admission threshold, not a hard aggregate limit.
The journal reports waits, run and job IDs, sampled memory peaks in bytes, CPU
and throttling in microseconds, and separate job-container metrics when present.
Worker PID and process start time identify each grant, including across a
coordinator restart. Worker exit releases the grant even after cancellation.

To roll back, first route workflows away from dedicated labels and let existing
jobs finish. Remove the installed admission hook file `job-hooks/admission.py`
from participating slots, then remove only the installer drop-ins and reload
the user manager. Restore the original controller configs and restart those
controllers. Disable the admission service once all participating hooks are
removed. Retire extra JIT listeners only after they drain.

### Local release build image

The optional Jammy image bundles native and ARM cross compilers and OpenSSL
headers. Build once and seed each host from that same saved image. The seed
script starts a read-only registry on loopback after writing the image.
Choose a free port and a fresh volume for a new revision. Pin the digest
reported by the registry in the consuming workflow. Check the digest on every
host before switching workflows. A rebuild can change package versions.

```bash
docker build -t 127.0.0.1:5271/fleet/jammy:v1 - < linux/edgecode-jammy.Dockerfile
docker save 127.0.0.1:5271/fleet/jammy:v1 | linux/seed-registry.sh
```

## Test

```bash
for test_script in tests/*.sh; do
  /bin/bash "$test_script"
done
pnpm --dir runnerctl-app test
./security-audit.sh
```

On Windows, run the end-to-end smoke test from an elevated PowerShell, and the Node tests:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\windows-smoke.ps1
pnpm --dir runnerctl-app test
```

The smoke test works on a sandboxed copy of the kit with a fake runner image
and `example-org` task names; it needs no network access or GitHub
credentials. It covers registration, owner-only access lists, the supervisor's
restart behavior, live CPU caps, graceful stop, the DPAPI-protected JIT
handoff, job hooks, and kit-level tasks. It then removes its tasks. Node tests that drive the bash
scripts need Linux or macOS.

## Troubleshooting

- **Runner archive missing:** run `./prepare.sh`.
- **Manifest still contains `CHANGE_ME`:** edit `fleet.tsv`.
- **Registration token rejected:** generate a fresh token from the exact
  repository, organization, or enterprise scope identified by that row's URL.
- **Runner name already exists:** stop the old runner and deliberately use
  `--replace-existing`, or delete the old GitHub registration.
- **Service starts but runner stays offline:** inspect
  `<runner-directory>/_diag/Runner_*.log`.
- **Dashboard cannot find Node.js:** keep the bundled runner archive beside
  `runnerctl`; it extracts the runner's embedded Node executable when needed.
- **Dashboard disk I/O is unavailable:** install Xcode Command Line Tools with
  `xcode-select --install`, then restart `./runnerctl` so it can build the local
  `proc_pid_rusage` helper.
- **Dashboard network I/O says starting:** leave it open for at least five
  seconds so macOS `nettop` can emit its first process sample.
- **Insufficient disk:** clean old `_work` and tool caches or move the runner
  prefix to a larger volume before registration.
- **Apple build commands missing:** install/select full Xcode, accept its
  license, and install CocoaPods before running Apple build workflows.
- **Windows: scripts are blocked by execution policy:** run them with
  `powershell -NoProfile -ExecutionPolicy Bypass -File SCRIPT`.
- **Windows: `gh auth login` cannot find Git after installing it:** terminals
  opened before the install keep the old `PATH`, including new tabs of an app
  that was already running. Restart the terminal app, or reload `PATH` with
  `$env:PATH = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User')`.
- **Windows: autoscaling gets HTTP 403 from the runner APIs:** the GitHub token
  lacks `admin:org`. `gh auth status` lists its scopes; log in again with the
  command in [Windows hosts](#windows-hosts), or better, use a dedicated token
  (see [Autoscaler GitHub token](#autoscaler-github-token)).
- **Health alert `autoscaler-auth`:** the controller is running but GitHub
  rejects its calls (HTTP 401/403), it has no token, or it refuses a token file
  that is not owner-only. Ephemeral runners are not re-registered after their
  jobs, so the org's jobs queue with no runners. The usual cause is a `gh auth
  login` without `admin:org`. Create a dedicated token and store it in
  `.autoscale-token` ([Autoscaler GitHub token](#autoscaler-github-token)); no
  restart is needed. `cat .autoscale-health.json` shows the error kind, status
  and token source.
- **Health alert `autoscaler-starved`:** GitHub answers, but jobs for the
  controller's labels have queued while none of its runners is online. Check the
  controller journal for registration or slot errors (blocked or quarantined
  slots), and `./runnerctl autoscale --dry-run`.
- **Health alert `runner-deprecated` or `runner-update-refused`:** GitHub
  refuses the slots' runner version and no verified newer runner is ready.
  `cat .autoscale-runner-update.json` shows whether updates are `off`, the
  release was refused (and why), or downloads fail. Never bypass verification;
  a refused release usually means GitHub has not yet published both checksums,
  and the next check retries. See
  [Recovering from a deprecated runner version](#recovering-from-a-deprecated-runner-version).
- **A slot stays `slot-blocked` after a deprecation:** its listener had taken a
  job, or its evidence is incomplete, so it is left for you. Confirm no listener,
  job, or job child process remains (`pgrep -af .runners/NAME/`), delete its
  registration if GitHub still lists it (`gh api -X DELETE
  orgs/ORG/actions/runners/ID`, the id from `.autoscale-generation.json`), run
  `./svc.sh stop` in the slot, remove `.runner`, `.credentials`,
  `.credentials_rsaparams` and `.autoscale-inflight.json`, write
  `{"phase":"ready"}` to `.autoscale-state.json`, and leave it stopped: the
  controller updates its files and starts it before its next registration.
- **Health alert `slot-update-interrupted`:** a runner file roll stopped after
  its commit point and the controller could not finish it. Inspect
  `.autoscale-update.json`, `.autoscale-update-new/` and `.autoscale-update-old/`
  in the slot; with the slot idle, either move the staged entries into place or
  restore the old ones, then delete the journal and both directories.
- **Health alert `autoscaler-stale`:** the controller service is active but has
  not finished a poll for several intervals, so it is probably hung; inspect its
  journal, then restart it with `./runnerctl autoscale --enable`. Right after an
  upgrade, a controller started before health reporting existed raises this
  until it is restarted.
- **Health warning `autoscaler-personal-token`:** the controller uses `gh auth
  token`. It works, but any `gh auth login` can change its scopes. Switch to
  `.autoscale-token`. Once it has alerted, the org's incident stays open until
  it clears; other problems still report their own recovery as updates.
- **Windows: a runner task is Running but the runner is offline:** inspect
  `<runner-directory>\_diag\runsvc-supervisor.log`, `runsvc.err.log`, and
  `Runner_*.log`. Confirm the task uses S4U logon and a startup trigger;
  older interactive tasks must be reinstalled to run without a desktop login.

Autoscaling recovery and portability notes:

- Config changes are validated each poll. Invalid edits keep the last valid settings and produce an aggregate diagnostic. To provision additional slots, run `./runnerctl autoscale --disable`, edit the config, then `./runnerctl autoscale --prepare`. Disabling the controller does not stop runner services.
- One unavailable slot reserves capacity conservatively and receives no commands; healthy slots keep CPU control and can accept fresh registrations. HTTP registration rejections (400, 401, 403, 404, 422, 429) release their reservation for retry. Network failures, conflicts, and ambiguous server outcomes remain blocked for inspection.
- Current controllers and workers use kernel-owned loopback TCP locks, released automatically after a crash. Locks serve no protocol and contain no credentials. A deterministic port collision fails closed with a lock diagnostic. Legacy live PID locks are honored during upgrades. An interrupted generation remains blocked even after its lock is recovered; never replay its credentials.
- CPU quotas exclude idle listeners: counting them gave every job a sliver of the budget (0.6 CPU each in a 16-slot pool under pressure, which timed out a five-minute job). A listener that takes work between polls can overshoot the budget until the next poll; runners share contended CPU with interactive work by cgroup weight, and the per-runner floor keeps every job moving. Linux quota updates are batched for service-manager reloads. Available memory comes from Linux `MemAvailable`, macOS `memory_pressure -Q`, or Windows available physical memory; unavailable metrics conservatively block growth. macOS controller logs are bounded to approximately 1 MiB between polls.
- Use Node.js 24 or newer. The launcher prefers its bundled runtime and validates an explicit override. For a proxy, configure `HTTPS_PROXY`/`NO_PROXY` and `NODE_USE_ENV_PROXY=1` in the controller's private service environment (or foreground shell). These settings are not copied into the generated public service template; provisioning inherits only the explicit proxy/certificate variables, not GitHub tokens. Keep proxy credentials in an owner-only service environment file, outside Git.
- Public packages copy an explicit source allowlist and install dependencies in clean staging with `pnpm --frozen-lockfile --ignore-scripts`. Building requires pnpm and registry access or a populated package cache. Local dependency trees and unrelated files under source directories are excluded. New public source files must be added explicitly to `.gitignore` and, when shipped, the packaging allowlist.
- Supported targets are Linux x64, Apple-silicon macOS, and Windows x64, not arbitrary operating systems. macOS and Windows runtime changes require native validation on those hosts; on Windows, run `tests\windows-smoke.ps1`. Updating a worker script on disk takes effect when its parked supervisor is safely restarted; never restart a service that may own a job merely to deploy an update.

Final review recovery details:

- `--prepare` saves generated runner names into the private configuration before provisioning. Subsequent hardware changes adjust bounds while retaining every managed slot. To add capacity after a resize, disable the controller, add new slot names, and rerun preparation. Bare monitoring requires preparation first when no explicit slot list exists.
- A local start or handoff failure quarantines that slot for the controller process lifetime and allows later healthy slots to start. Repair the local service, inspect ambiguous lifecycle state, and restart only the controller to retry. Registration API failures retain their separate ambiguity rules.
- A reboot can interrupt even an idle ephemeral listener, and its slot parks as blocked. The controller recovers such a slot by itself when its files prove the cause: it is blocked with its consumed handoff and nothing newer, the handoff predates the current boot (with a minute of clock slack), and no listener or job log started since. A job that generation was running died with the host. Once GitHub lists the registration offline and idle (a job GitHub still shows as busy waits until GitHub marks it lost), the controller removes it, stops the parked supervisor, confirms its lock is free, journals and deletes the dead credentials and handoff, and marks the slot ready for a fresh registration. Credentials are never replayed. A slot that ran anything since the boot stays blocked for the manual steps under [Troubleshooting](#troubleshooting).
- Runner service templates require kit, runner, and runtime paths without whitespace or shell/XML special characters. Use a simple path such as `/srv/runner-fleet` or `$HOME/runner-fleet`; unsupported paths are rejected before service provisioning. Controller-only paths are escaped independently. Windows paths may contain spaces but not quotes, percent signs, or other special characters, because scheduled task actions expand `%VARIABLES%`.

macOS runner services are root LaunchDaemons, or agents in the account's launchd user domain after `set-launchd-domain user`; both start at boot without a login. Windows scheduled tasks use S4U logon and start at boot without a desktop login. `svc.ps1 stop` and `status` also work from other logon sessions. Template updates require a safe service reload after its generation finishes; `kickstart` alone does not reload a changed plist.
