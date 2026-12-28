import { execFile } from 'node:child_process';
import { existsSync, promises as fs } from 'node:fs';
import path from 'node:path';
import { promisify } from 'node:util';
import { parseRegistry } from './runnerctl-core.mjs';

const run = promisify(execFile);
const socket = '/var/run/docker.sock';
const GiB = 2 ** 30;
const format = '{{.Id}} {{.HostConfig.Memory}} {{.HostConfig.MemorySwap}} {{range .Mounts}}{{if eq .Destination "/__w"}}{{json .Source}}{{end}}{{end}}';

async function localDocker(args) {
  // Never follow a runner's remote Docker context or pass controller credentials.
  const { stdout } = await run('docker', ['--host', 'unix://' + socket, ...args], {
    timeout: 10000, env: { PATH: '/usr/local/bin:/usr/bin:/bin', HOME: process.env.HOME },
  });
  return stdout.trim();
}

export function dockerLimits(memory, total, capGiB) {
  const ram = Math.min(memory || Infinity, capGiB * GiB);
  // Docker expresses memory-swap as a combined limit. Keep a smaller swap
  // allowance even when lowering RAM, including a workflow that forbids swap.
  const swap = total > 0 ? Math.max(0, total - memory) : total === 0 && memory ? memory : Infinity;
  const combined = ram + Math.min(swap, 2 * GiB);
  return ram === memory && total === combined ? null : { ram, combined };
}

export async function enforceDockerMemory(c, registry, docker = localDocker) {
  const names = new Set([...c.runners, ...c.baselineRunners]);
  const roots = new Map(parseRegistry(registry).filter(r => names.has(r.name))
    .map(r => [path.resolve(r.directory, '_work'), c.warmSlots?.[r.name]?.dockerGiB ?? c.dockerMemoryGiB]));
  if (!roots.size) return 0;
  const list = await docker(['ps', '--quiet', '--no-trunc', '--filter', 'volume=/__w']);
  let changed = 0;
  let failed = false;
  for (const id of list.split(/\s+/)) {
    if (!/^[0-9a-f]{64}$/.test(id)) continue;
    try {
      const row = await docker(['inspect', '--type', 'container', '--format', format, id]);
      const match = /^([0-9a-f]{64}) (\d+) (-?\d+) (".*")$/.exec(row);
      if (!match || match[1] !== id || !roots.has(JSON.parse(match[4]))) continue;
      const limits = dockerLimits(Number(match[2]), Number(match[3]), roots.get(JSON.parse(match[4])));
      if (!limits) continue;
      await docker(['update', '--memory', String(limits.ram), '--memory-swap', String(limits.combined), id]);
      changed++;
    } catch {
      // Short-lived containers can disappear between listing and inspection.
      // Keep handling other jobs and retry survivors on the next pass.
      failed = true;
    }
  }
  if (failed) throw new Error('Docker memory reconciliation incomplete');
  return changed;
}

// Independent of queue polling and GitHub availability. Only an applying
// controller owns the timer. A slow daemon cannot overlap successive passes.
export function watchDockerMemory(root, config) {
  if (process.platform !== 'linux') return () => {};
  let pending;
  let warned = false;
  function tick() {
    if (pending || !existsSync(socket)) return;
    pending = fs.readFile(path.join(root, 'runners.tsv'), 'utf8')
      .then(registry => enforceDockerMemory(config(), registry))
      .then(count => {
        if (count) console.log('Applied Docker memory limits to ' + count + ' job container(s)');
        warned = false;
      }).catch(() => {
        if (!warned) console.error('Docker memory limits could not be verified; retrying');
        warned = true;
      }).finally(() => { pending = undefined; });
  }
  tick();
  const timer = setInterval(tick, 5000);
  timer.unref();
  return async () => { clearInterval(timer); await pending; };
}
