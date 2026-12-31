"""Single writer for all local runner pools. No GitHub access or job environment."""
import fcntl
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

GIB = 1 << 30
STATE = Path(f"/run/user/{os.getuid()}/runnerctl")
CG = Path("/sys/fs/cgroup")
UNITS = CG / f"user.slice/user-{os.getuid()}.slice/user@{os.getuid()}.service/runners.slice"


def write(path, value):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(value))
    tmp.chmod(0o600)
    tmp.replace(path)


def identity(pid):
    # PID reuse must never release a different job or inherit its reservation.
    stat = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
    return f"{pid}-{stat[19]}"


def request(pid):
    key = identity(pid)
    ref = os.getenv("GITHUB_REF", "")
    priority = ref in ("refs/heads/main", "refs/heads/master") or ref.startswith(("refs/tags/", "refs/heads/release/candidate-"))
    STATE.mkdir(mode=0o700, exist_ok=True)
    write(STATE / (key + ".request"), dict(production=priority, at=time.monotonic(),
          run=os.getenv("GITHUB_RUN_ID", ""), job=os.getenv("GITHUB_JOB", "")[:80]))
    start = time.monotonic()
    while not (STATE / (key + ".grant")).exists():
        if not (STATE / (key + ".request")).exists():
            raise RuntimeError("Worker not tracked by fleet admission")
        heartbeat = STATE / "heartbeat"
        if time.monotonic() - start > 60 and (not heartbeat.exists() or time.time() - heartbeat.stat().st_mtime > 60):
            raise RuntimeError("Fleet admission stopped")
        time.sleep(0.5)
    print(f"Fleet admission took {time.monotonic() - start:.1f}s")


def values(file):
    return {k.rstrip(":"): int(v) for k, v, *_ in map(str.split, file.read_text().splitlines())}


def pressure(device):
    return float(Path("/proc/pressure", device).read_text().splitlines()[1].split()[1].split("=")[1])


def sample(previous, disk):
    cpu = list(map(int, Path("/proc/stat").read_text().splitlines()[0].split()[1:9]))
    idle, total = cpu[3], sum(cpu)
    swap = values(Path("/proc/vmstat"))["pswpout"]
    last_idle, last_total, last_swap = previous or (idle, total, swap)
    free = values(Path("/proc/meminfo"))["MemAvailable"] / 1048576
    return dict(free=round(free, 2), idle=round(100 * (idle - last_idle) / max(1, total - last_total)),
                swapOut=swap - last_swap, memoryPSI=pressure("memory"), ioPSI=pressure("io"),
                disk=shutil.disk_usage(disk).free // GIB), (idle, total, swap)


def reservation(job):
    return job.get("jobRam", {}).get(job.get("job"), job["ram"])


def cpu_reservation(job):
    return job.get("jobCpu", {}).get(job.get("job"), job["cpu"])


def choose(config, host, active, waiting, now):
    # Charge the larger of the reservation and observed non-reclaimable use.
    # MemAvailable already subtracts resident pages, reserve only future growth.
    ram = sum(max(reservation(j), j["resident"]) for j in active)
    growth = sum(max(0, reservation(j) - j["resident"]) for j in active)
    cpu = sum(cpu_reservation(j) for j in active)
    pressure = host["memoryPSI"] >= 1 or host["swapOut"] >= 1024 or host["ioPSI"] >= 10
    idle = host["idle"] >= 50 and not pressure and host["free"] > config["reserve"]
    if host["disk"] < 10 or host["memoryPSI"] >= 5:
        return []
    grants = []
    protected = None

    def order(j, when=now):
        # Age background work up to P2. Never jump the deployment queue.
        return min(j["priority"], max(2, j["priority"] - int((when - j["at"]) / 300))), j["at"]

    def drains_before(active_job, waiter):
        start = active_job.get("grantedAt", 0)
        if start < waiter["at"] + 300:
            return True
        # An older build can start late. Count it as earlier work only
        # if it was ahead in the queue when granted, not a backfill.
        return (active_job["at"] < waiter["at"] and
                order(active_job, start) < order(waiter, start))

    for j in sorted(waiting, key=order):
        needed = reservation(j)
        cores = cpu_reservation(j)
        urgent = j["priority"] < 2
        age = now - j["at"]
        if not urgent and ((pressure and age < 60) or (host["idle"] < 8 and age < 15)):
            continue
        # Keep one four-core verification slot available as batch work fills
        # the host. Aged jobs can still backfill while the active cohort drains.
        reserve = 0 if urgent else 8
        if (cpu + cores > (28 if idle else 24) - (0 if urgent else 4) or
                ram + needed + reserve > config["budget"] or
                host["free"] - growth - needed < config["emergency"] + reserve):
            # New work must leave room for the oldest blocked job in
            # priority order once earlier work finishes.
            if age > 300 and active and protected is None:
                draining = [a for a in active if drains_before(a, j)]
                protected = (
                    sum(cpu_reservation(a) for a in draining) - cores - (0 if urgent else 4),
                    sum(max(reservation(a), a["resident"]) for a in draining) - needed - reserve,
                )
            continue
        if protected is not None:
            cpu_credit, ram_credit = protected
            if (cpu + cores > (28 if idle else 24) + cpu_credit or
                    ram + needed > config["budget"] + ram_credit or
                    host["free"] - growth - needed + ram_credit < config["emergency"]):
                continue
        grants.append(j)
        ram += needed
        growth += needed
        cpu += cores
    return grants


def docker_groups(slots):
    # Inspect only local job mounts, never the container environment.
    def docker(*args):
        return subprocess.check_output(["/usr/bin/docker", "--host", "unix:///var/run/docker.sock", *args],
                                       text=True, timeout=3).splitlines()
    ids = docker("ps", "-q", "--filter", "volume=/__w")
    if not ids:
        return {}
    roots = {s["work"]: unit for unit, s in slots.items()}
    result = {}
    fmt = '{{.State.Pid}} {{range .Mounts}}{{if eq .Destination "/__w"}}{{.Source}}{{end}}{{end}}'
    for line in docker("inspect", "--format", fmt, *ids):
        pid, _, root = line.partition(" ")
        if root in roots and pid.isdigit():
            try:
                group = Path(f"/proc/{pid}/cgroup").read_text().strip().split("::/", 1)[1]
                result[roots[root]] = CG / group
            except (OSError, IndexError):
                pass
    return result


def usage(group):
    mem = values(group / "memory.stat")
    cpu = values(group / "cpu.stat")
    return dict(rss=mem["anon"] + mem.get("shmem", 0) + mem.get("kernel", 0),
                file=mem["file"], cpu=cpu["usage_usec"], throttled=cpu.get("throttled_usec", 0))


def workers(slots):
    for unit, slot in slots.items():
        group = UNITS / unit
        for root in (group / "runner-job", group):
            try:
                pids = (root / "cgroup.procs").read_text().split()
            except FileNotFoundError:
                continue
            for pid in pids:
                try:
                    if Path(f"/proc/{pid}/comm").read_text().strip() == "Runner.Worker":
                        yield identity(pid), unit, slot
                        break
                except (ProcessLookupError, FileNotFoundError, PermissionError):
                    continue


def limits(slot):
    weight = [1000, 800, 400, 150, 75][slot["priority"]]
    return f"[Service]\nCPUWeight={weight}\nMemoryHigh={slot['high']}G\nMemoryMax={slot['max']}G\nMemorySwapMax=2G\n"


def ensure_limits(unit, slot):
    path = Path.home() / ".config/systemd/user" / (unit + ".d/80-admission.conf")
    if path.exists() and path.read_text() == limits(slot):
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".pending")
    tmp.write_text(limits(slot))
    tmp.replace(path)
    subprocess.run(["systemctl", "--user", "daemon-reload"], check=True, timeout=30)


def monitor(config):
    STATE.mkdir(mode=0o700, exist_ok=True)
    lock = (STATE / "lock").open("w")
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    stats, containers = {}, {}
    previous = None
    last = last_report = -100
    while True:
        now = time.monotonic()
        host, previous = sample(previous, config["disk"])
        if now - last >= 5:
            try:
                containers = docker_groups(config["slots"])
            except (OSError, subprocess.SubprocessError):
                print("Docker metrics unavailable", flush=True)
            last = now
        active, waiting, seen = [], [], set()
        for key, unit, slot in workers(config["slots"]):
            seen.add(key)
            req = STATE / (key + ".request")
            grant = STATE / (key + ".grant")
            data = json.loads(req.read_text()) if req.exists() else {}
            job = dict(slot, key=key, unit=unit)
            if data:
                job.update(at=data["at"], run=data["run"], job=data["job"])
            # Job priorities can be raised for known verification and recovery
            # steps even while the previous workflow revision is draining.
            if data:
                job["priority"] = min(job["priority"], config.get("priorities", {}).get(data["job"], 4))
            if data.get("production"):
                job["priority"] = 0
            if data and not grant.exists():
                waiting.append(job)
                continue
            if data:
                # Old boolean grants predate the backfill policy.
                job["grantedAt"] = json.loads(grant.read_text())
            # Workers that predate installation are charged but never interrupted.
            try:
                metrics = usage(UNITS / unit)
            except FileNotFoundError:
                continue
            if unit in containers:
                try:
                    metrics.update({"docker_" + k: v for k, v in usage(containers[unit]).items()})
                except FileNotFoundError:
                    pass
            job["resident"] = (metrics["rss"] + metrics.get("docker_rss", 0)) / GIB
            active.append(job)
            row = stats.setdefault(key, dict(unit=unit, run=data.get("run"), job=data.get("job"), start=now,
                                             baseline=metrics.copy(), peaks={}))
            if data:
                row.update(run=data["run"], job=data["job"])
            for field, value in metrics.items():
                if field.endswith(("cpu", "throttled")):
                    value -= row["baseline"].get(field, 0)
                row["peaks"][field] = max(row["peaks"].get(field, 0), value)
        for key in stats.keys() - seen:
            record = stats.pop(key)
            record.pop("baseline")
            record["seconds"] = round(now - record.pop("start"))
            print(json.dumps(record), flush=True)
        for path in STATE.iterdir():
            if path.suffix in (".grant", ".request") and path.stem not in seen and time.time() - path.stat().st_mtime > 30:
                path.unlink(missing_ok=True)
        grants = choose(config, host, active, waiting, now)
        for job in grants:
            ensure_limits(job["unit"], job)
            write(STATE / (job["key"] + ".grant"), now)
            print(json.dumps(dict(granted=job["job"], run=job["run"], role=job["role"], ram=reservation(job), cpu=cpu_reservation(job),
                                  wait=round(now - job["at"], 1), **host)), flush=True)
        if now - last_report >= 30:
            print(json.dumps(dict(active=len(active), waiting=len(waiting), **host)), flush=True)
            last_report = now
        # GitHub marks a listener busy even while the started hook sleeps.
        # Share only the local work paths still waiting after this tick.
        write(STATE / "heartbeat", dict(at=time.time(), waiting=[
            j["work"] for j in waiting if j not in grants
        ]))
        time.sleep(1)


if __name__ == "__main__":
    if sys.argv[1] == "request":
        request(sys.argv[2])
    else:
        monitor(json.loads(Path(sys.argv[1]).read_text()))
