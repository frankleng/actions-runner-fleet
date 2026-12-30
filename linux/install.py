"""Install one host's private profile from a stable checkout, preserving kit state."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import re
import subprocess
import time

from admission import STATE, workers, limits

KIT = Path(__file__).resolve().parents[1]
USER = Path.home() / ".config/systemd/user"
CONFIG = Path.home() / ".config/runnerctl"
SERVICE = "runnerctl-admission.service"


def save(path, content, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".new")
    with tmp.open("x") as f:
        f.write(content)
    tmp.chmod(mode)
    tmp.replace(path)


def system(*args):
    subprocess.run(["systemctl", "--user", *args], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", type=Path)
    parser.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    os.umask(0o077)
    profile = json.loads(args.profile.read_text())
    config = {k: profile[k] for k in ("budget", "disk", "emergency", "reserve")}
    if not Path(config["disk"]).is_dir() or any(
            type(config[k]) not in (int, float) or not math.isfinite(config[k]) or config[k] <= 0
            for k in ("budget", "reserve", "emergency")):
        raise ValueError("Invalid host budget or disk")
    if not profile["pools"]:
        raise ValueError("Empty fleet")
    for spec in profile["roles"].values():
        if (any(type(spec[k]) != int for k in ("cpu", "ram", "priority", "high", "max")) or
                not 0 <= spec["priority"] <= 4 or not 1 <= spec["cpu"] <= 8 or
                not 1 <= spec["ram"] <= spec["high"] <= spec["max"] or
                spec["ram"] + (8 if spec["priority"] >= 2 else 0) > config["budget"]):
            raise ValueError("Invalid or unschedulable role")
        for key, limit in (("jobRam", "ram"), ("jobCpu", "cpu")):
            overrides = spec.get(key, {})
            if not isinstance(overrides, dict) or any(
                    not name or len(name) > 80 or type(value) != int or not 1 <= value <= spec[limit]
                    for name, value in overrides.items()):
                raise ValueError(f"Invalid per-job {limit} reservation")
    config["slots"] = {}
    config["priorities"] = profile.get("priorities", {})
    if any(type(v) != int or not 0 <= v <= 4 for v in config["priorities"].values()):
        raise ValueError("Invalid job priorities")
    controllers = {}
    hooks = {}
    for pool in profile["pools"]:
        root = Path(pool["root"]).resolve()
        raw = json.loads((root / "autoscale.json").read_text())
        if raw["target"] != pool["target"] or raw.get("baselineRunners"):
            raise ValueError("Wrong target or persistent pool")
        suffix = hashlib.sha256(str(root).encode()).hexdigest()[:12]
        controller = f"runnerctl-autoscale-{suffix}.service"
        if controller in controllers or not (USER / controller).is_file():
            raise ValueError(controller)
        node = next((root / "host-tools").glob("node-24.*/bin/node"))
        slots = {}
        for name, role in pool["slots"].items():
            if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*", name):
                raise ValueError("Invalid runner name")
            spec = profile["roles"][role]
            folder = root / ".runners" / name
            if folder.resolve() != folder:
                raise ValueError("Redirected runner folder")
            identity = json.loads((folder / ".autoscale-slot.json").read_text())
            if identity != dict(version=1, agentName=name, gitHubUrl="https://github.com/" + raw["target"]):
                raise ValueError("Wrong slot identity")
            unit = Path((folder / ".service").read_text().strip()).name
            if unit in config["slots"] or not re.fullmatch(r"actions\.runner\.[\w.-]+\.service", unit) or not (USER / unit).exists():
                raise ValueError(unit)
            if (folder / "job-hooks").is_symlink():
                raise ValueError("Redirected hook folder")
            hooks[unit] = folder / "job-hooks"
            config["slots"][unit] = dict(role=role, work=str(folder / "_work"), jobRam=spec.get("jobRam", {}),
                                        jobCpu=spec.get("jobCpu", {}),
                                        **{k: spec[k] for k in ("priority", "ram", "cpu", "high", "max")})
            slots[name] = dict(labels=spec.get("labels", raw["labels"]), cpuPercent=spec["cpu"] * 100,
                               dockerGiB=spec.get("dockerGiB", 20))
        raw.update(minRunners=len(slots), maxRunners=len(slots), runners=list(slots), warmSlots=slots,
                   intervalSeconds=pool.get("interval", 20), minFreeMemoryPercent=10,
                   pressureCpuBudgetPercent=60, cpuBudgetPercent=75, minCpuQuotaPercent=100,
                   maxCpuQuotaPercent=800, linuxIdleCpuBoostPercent=pool.get("boost", 0), dockerMemoryGiB=24)
        file = CONFIG / f"{suffix}.json"
        command = [str(node), str(KIT / "runnerctl-app/bin/runnerctl-autoscale.mjs"), "--config", str(file)]
        if any(not re.fullmatch(r"[a-zA-Z0-9_./+-]+", v) for v in [*command, str(root)]):
            raise ValueError("Unsupported service path")
        # Check staged configuration before switching the service to it.
        trial = file.with_suffix(".trial")
        save(trial, json.dumps(raw, indent=2))
        try:
            subprocess.run([*command[:-1], str(trial), "--dry-run"], check=True,
                           env={**os.environ, "RUNNER_FLEET_STATE_ROOT": str(root)})
        finally:
            trial.unlink(missing_ok=True)
        controllers[controller] = (root, command, raw)
    # A removed unit would still invoke its admission hook. Refuse the
    # partial rollout instead of parking its next job indefinitely.
    current = CONFIG / "host.json"
    if current.exists() and json.loads(current.read_text())["slots"].keys() - config["slots"].keys():
        raise ValueError("Drain and uninstall removed slots first")
    if not args.apply:
        return

    save(CONFIG / "host.json", json.dumps(config, indent=2))
    save(USER / SERVICE, f"""[Unit]
Description=Fleet host admission and job accounting
[Service]
ExecStart=/usr/bin/python3 -B {KIT}/linux/admission.py {CONFIG}/host.json
Restart=always
RestartSec=2
UMask=0077
[Install]
WantedBy=default.target
""")
    system("daemon-reload")
    system("enable", SERVICE)
    started = time.time()
    system("restart", SERVICE)
    for _ in range(50):
        if (STATE / "heartbeat").exists() and (STATE / "heartbeat").stat().st_mtime >= started:
            break
        time.sleep(.2)
    else:
        raise RuntimeError("Admission service not ready")
    for unit, folder in hooks.items():
        save(folder / "admission.py", (KIT / "linux/admission.py").read_text())
        save(folder / "runner-job-started.sh", (KIT / "overlay/runner-job-temp.sh").read_text(), 0o700)
        slot = config["slots"][unit]
        # Defer new ceilings until a pre-install worker exits. The coordinator
        # applies the same limits before admitting this slot's next job.
        if not list(workers({unit: slot})):
            save(USER / (unit + ".d/80-admission.conf"), limits(slot))
    timers = []
    for controller, (root, command, raw) in controllers.items():
        # Preserve existing alert destinations. A host without a configured
        # destination still records warnings and fails on actionable errors.
        health = controller.replace("autoscale", "health")
        timer = health.replace(".service", ".timer")
        if not (USER / health).exists():
            save(USER / health, "[Service]\nType=oneshot\n")
        if not (USER / timer).exists():
            save(USER / timer, "[Timer]\nOnBootSec=5min\nOnUnitActiveSec=5min\n[Install]\nWantedBy=timers.target\n")
        timers.append(timer)
        mode = "" if any((root / leaf).exists() for leaf in (".health-github-repo", ".health-webhook")) else " --journal"
        save(USER / (health + ".d/80-admission.conf"), f"""[Service]
Environment=RUNNER_FLEET_STATE_ROOT={root}
Environment=PATH={Path.home()}/.local/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=
ExecStart={command[0]} {KIT}/runnerctl-app/bin/runnerctl-health.mjs{mode}
""")
        save(Path(command[-1]), json.dumps(raw, indent=2))
        save(USER / (controller + ".d/80-admission.conf"), f"""[Unit]
Wants={SERVICE}
After={SERVICE}
[Service]
Environment=RUNNER_FLEET_STATE_ROOT={root}
ExecStart=
ExecStart={' '.join(command)} --watch --apply
""")
    system("daemon-reload")
    for controller in controllers:
        system("restart", controller)
    system("enable", "--now", *timers)


if __name__ == "__main__":
    main()
