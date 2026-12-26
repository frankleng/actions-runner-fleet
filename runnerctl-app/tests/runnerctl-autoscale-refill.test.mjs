import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, mkdir, copyFile, writeFile, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';
import { execFile } from 'node:child_process';
import { validateConfig, plan, refillWindow, refillCandidates, runnerSnapshot, REFILL_RATE_FLOOR } from '../lib/runnerctl-autoscale.mjs';

const exec = promisify(execFile);
const config = (extra = {}) => validateConfig({
  scope: 'organization', target: 'example-org', labels: ['self-hosted'], runnerGroupId: 1,
  repositories: ['example-org/example-repo'], minRunners: 1, maxRunners: 2, ...extra
});

function refillPool({ minRunners = 1, maxRunners = 2, slots = maxRunners, busy = maxRunners, queued = 1, ...extra } = {}) {
  const runners = Array.from({ length: slots }, (_, i) => ({
    name: `runner-${i + 1}`, id: i + 1, status: 'online', labels: [{ name: 'self-hosted' }],
    registered: i < maxRunners, busy: i < busy
  }));
  const c = config({ minRunners, maxRunners, runners: runners.map(r => r.name),
    refillOnCompletion: true, pressureQueueGraceSeconds: 30, ...extra });
  const local = new Map(runners.map(r => [r.name, {
    id: r.id, directory: r.name, running: true, active: r.registered, phase: r.registered ? 'running' : 'ready'
  }]));
  const data = { runners, queued, queuedAt: Array(queued).fill(0) };
  const host = { cpus: 32, load: 2, freeMemoryPercent: 60 };
  const p = plan(c, data, local, host, {}, 60000);
  const window = refillWindow(c, p, local, data, REFILL_RATE_FLOOR, 60000);
  const complete = name => {
    Object.assign(local.get(name), { active: false, phase: 'ready' });
    Object.assign(data.runners.find(r => r.name === name), { busy: false, registered: false });
  };
  return { c, data, local, p, window, complete };
}

test('early refill is opt-in and requires a clean poll, known generations and API headroom', () => {
  assert.equal(config().refillOnCompletion, false);
  for (const value of [1, 'true', null]) assert.throws(() => config({ refillOnCompletion: value }));
  const { c, p, local, data } = refillPool();
  const open = () => refillWindow(c, p, local, data, 3000);
  for (const remaining of [REFILL_RATE_FLOOR - 1, undefined, NaN, Infinity]) {
    assert.equal(refillWindow(c, p, local, data, remaining), null);
  }
  assert.equal(refillPool({ refillOnCompletion: false }).window, null);
  assert.equal(refillWindow({ ...c, baselineRunners: ['fixed'] }, p, local, data, 3000), null);
  assert.equal(refillWindow(c, { ...p, desired: 1 }, local, data, 3000), null);
  data.runners[0].unavailable = true;
  assert.equal(open(), null);
  data.runners[0].unavailable = false;
  local.get('runner-1').unavailable = true;
  assert.equal(open(), null);
  local.get('runner-1').unavailable = false;
  delete local.get('runner-1').id;
  assert.equal(open(), null);
});

test('early refill replaces only a completed generation, never growing into spare slots', async () => {
  for (const profile of [
    { minRunners: 1, maxRunners: 2, intervalSeconds: 30 },
    { minRunners: 2, maxRunners: 4, slots: 16, intervalSeconds: 20 },
    { minRunners: 2, maxRunners: 2, queued: 0, intervalSeconds: 15 }
  ]) {
    const { c, data, local, p, window, complete } = refillPool(profile);
    assert.equal(p.pressure, true);
    assert.equal(window.completions, 1);
    assert.equal(window.expires, 90000);
    assert.deepEqual(refillCandidates(c, window, local, data), []);
    const name = c.runners[c.maxRunners - 1];
    complete(name);
    const calls = [];
    const remote = await runnerSnapshot(c, async (endpoint, key) => {
      calls.push([endpoint, key]);
      return data.runners.filter(r => r.busy);
    }, local);
    assert.deepEqual(calls, [['/orgs/example-org/actions/runner-groups/1/runners', 'runners']]);
    assert.deepEqual(refillCandidates(c, window, local, remote), [name]);
    const slot = local.get(name);
    for (const changes of [{ phase: 'blocked' }, { active: true }, { running: false }, { unavailable: true }, { id: 99 }, { directory: 'other' }]) {
      assert.deepEqual(refillCandidates(c, window, new Map(local).set(name, { ...slot, ...changes }), remote), []);
    }
    remote.runners.find(r => r.name === name).registered = true;
    assert.deepEqual(refillCandidates(c, window, local, remote), []);
  }
});

test('warm replacements need no backlog, extra replacements spend only excess eligible demand', () => {
  const { c, p, local, data, complete, window } = refillPool({ minRunners: 2, maxRunners: 4, slots: 16, busy: 3, queued: 2 });
  assert.equal(window.excess, 1);
  const cached = refillWindow(c, p, local, { ...data, queueAgeMs: 20000 }, 3000);
  const freshJobs = refillWindow(c, { ...p, waiting: 0 }, local, data, 3000);
  assert.equal(cached.excess, 0);
  assert.equal(freshJobs.completions, 3);
  complete('runner-1');
  // The idle fourth listener can still take the last waiting job.
  assert.deepEqual(refillCandidates(c, window, local, data), []);
  data.runners[3].busy = true;
  assert.deepEqual(refillCandidates(c, window, local, data), ['runner-1']);
  assert.deepEqual(refillCandidates(c, cached, local, data), []);
  complete('runner-2');
  assert.equal(refillCandidates(c, window, local, data).length, 1);
  assert.deepEqual(refillCandidates(c, freshJobs, local, data), []);
  complete('runner-3');
  assert.equal(refillCandidates(c, freshJobs, local, data).length, 1);
  data.runners[3].unavailable = true;
  assert.deepEqual(refillCandidates(c, window, local, data), []);
});

test('simultaneous completions restore the warm floor without reviving a retiring pool', () => {
  const { c, p, local, data, complete, window } = refillPool({ minRunners: 2, maxRunners: 2, queued: 0 });
  assert.equal(refillWindow({ ...c, minRunners: 1 }, { ...p, desired: 1 }, local, data, 3000), null);
  complete('runner-1');
  complete('runner-2');
  assert.deepEqual(refillCandidates(c, window, local, data), c.runners);
  const spare = refillPool({ maxRunners: 2, slots: 3 });
  spare.complete('runner-1');
  spare.local.get('runner-3').active = true;
  assert.deepEqual(refillCandidates(spare.c, spare.window, spare.local, spare.data), []);
});

test('continuous refill checks the live slot once without resampling the queue or moving the next poll',
  { skip: process.platform !== 'linux', timeout: 30000 }, async t => {
  const encode = value => Buffer.from(JSON.stringify(value)).toString('base64');
  const jit = { runner: { id: 2, name: 'runner-2' }, encoded_jit_config: encode({
    '.runner': encode({ agentName: 'runner-2', agentId: 2, ephemeral: true, gitHubUrl: 'https://github.com/example-org', workFolder: '_work' }),
    '.credentials': encode({}), '.credentials_rsaparams': encode({})
  }) };
  const root = await mkdtemp(join(tmpdir(), 'autoscale-refill-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  for (const file of ['bin/runnerctl-autoscale.mjs', 'lib/runnerctl-core.mjs', 'lib/runnerctl-autoscale.mjs',
    'lib/runnerctl-autoscale-service.mjs', 'lib/runnerctl-platform.mjs', 'lib/runnerctl-runner-update.mjs']) {
    await mkdir(join(root, 'runnerctl-app', file.split('/')[0]), { recursive: true });
    await copyFile(new URL(`../${file}`, import.meta.url), join(root, 'runnerctl-app', file));
  }
  await writeFile(join(root, 'runnerctl-app/lib/runnerctl-docker-memory.mjs'), 'export function watchDockerMemory() {}');
  await mkdir(join(root, 'overlay'));
  await copyFile(new URL('../../overlay/autoscale-lock.mjs', import.meta.url), join(root, 'overlay/autoscale-lock.mjs'));
  const dir = join(root, 'runner-2');
  await mkdir(dir);
  const c = config({ minRunners: 1, maxRunners: 1, intervalSeconds: 15, refillOnCompletion: true, runnerUpdates: 'off',
    minCpuQuotaPercent: 100, maxCpuQuotaPercent: 100, labels: ['self-hosted'], runners: ['runner-2'] });
  await writeFile(join(root, 'runners.tsv'), `runner-2\t${dir}`);
  await writeFile(join(dir, '.autoscale-slot.json'), JSON.stringify({ version: 1, agentName: 'runner-2', gitHubUrl: 'https://github.com/example-org' }));
  await writeFile(join(dir, '.service'), 'installed');
  await writeFile(join(dir, 'svc.sh'), '#!/bin/sh\n[ "$1" = status ] || exit 1\necho Started:\necho "Live CPU quota: $(cat .cpu-quota)000 100000"\n', { mode: 0o700 });
  // Advance the controller's sleep clock, consuming a generation on the
  // first tick. Stop at the regular deadline, without touching user services.
  await writeFile(join(root, 'mock.mjs'), `
    import fs from 'node:fs';
    import timers from 'node:timers/promises';
    import { syncBuiltinESMExports } from 'node:module';
    const scenario = process.env.SCENARIO;
    const start = Date.now();
    let now = 0, lists = 0;
    Date.now = () => start + now;
    const read = fs.readFileSync;
    fs.readFileSync = (file, ...args) => file === '/proc/meminfo'
      ? 'MemTotal: 100 kB\\nMemAvailable: ' + (scenario === 'memory' && lists > 1 ? 1 : 75) + ' kB\\n'
      : read(file, ...args);
    timers.setTimeout = async ms => {
      now += ms;
      if (now === 1000) {
        fs.unlinkSync('runner-2/.runner');
        fs.writeFileSync('runner-2/.autoscale-state.json', '{"phase":"ready"}');
        if (scenario === 'config') fs.writeFileSync('autoscale.json', JSON.stringify(${JSON.stringify({ ...c, refillOnCompletion: false })}));
        if (scenario === 'boost') fs.writeFileSync('runner-2/.cpu-quota', '200');
        if (scenario === 'pending') fs.writeFileSync('runner-2/.autoscale-request.json', '{}');
      }
      const stopAt = ['budget', 'secondary'].includes(scenario) ? 60000 : 15000;
      if (now >= stopAt) { console.log('deadline ' + now); process.emit('SIGTERM'); }
    };
    syncBuiltinESMExports();
    globalThis.fetch = async (url, options) => {
      const reply = data => Response.json(data, { headers: { 'x-ratelimit-remaining': scenario === 'budget' && lists > 1 ? '499' : '3000' } });
      if (options.method === 'POST') {
        console.log('register ' + now);
        if (scenario === 'ambiguous') throw new Error('private-detail');
        return reply(${JSON.stringify(jit)});
      }
      if (url.includes('/runners?')) {
        console.log('list ' + now);
        if (lists && scenario === 'secondary') return Response.json({ message: 'private-secondary rate limit' },
          { status: 403, headers: { 'x-ratelimit-remaining': '3000' } });
        const runners = (++lists === 1 || scenario === 'stale') ?
          [{ name: 'runner-2', id: 1, status: 'online', busy: true, labels: [{ name: 'self-hosted' }] }] : [];
        return reply({ total_count: runners.length, runners });
      }
      console.log('queue ' + now);
      return reply({ workflow_runs: [], total_count: 0 });
    };
  `);
  for (const scenario of ['ok', 'disabled', 'preview', 'memory', 'stale', 'budget', 'secondary', 'config', 'pending', 'boost', 'ambiguous']) {
    await writeFile(join(root, 'autoscale.json'), JSON.stringify({ ...c, refillOnCompletion: scenario !== 'disabled' }));
    await writeFile(join(dir, '.cpu-quota'), '100');
    await writeFile(join(dir, '.runner'), JSON.stringify({ agentId: 1, ephemeral: true }));
    await writeFile(join(dir, '.autoscale-generation.json'), '{"id":1}');
    await writeFile(join(dir, '.autoscale-state.json'), '{"phase":"running"}');
    const args = ['--import', './mock.mjs', 'runnerctl-app/bin/runnerctl-autoscale.mjs'];
    if (scenario === 'preview') args.push('--dry-run', '--watch');
    const { stdout, stderr } = await exec(process.execPath, args, {
      cwd: root, env: { ...process.env, RUNNER_AUTOSCALE_TOKEN: 'private-test-value', SCENARIO: scenario }, timeout: 5000, killSignal: 'SIGKILL'
    });
    if (['budget', 'secondary'].includes(scenario)) {
      assert.match(stdout, /deadline 60000/, scenario);
      // The next three local CPU polls run without any GitHub requests.
      assert.equal(stdout.match(/"queueAvailable":false/g)?.length, 3, scenario);
    } else assert.match(stdout, /deadline 15000/, scenario);
    assert.equal(stdout.match(/^queue /gm)?.length, 5, scenario);
    assert.equal(stdout.match(/^list /gm)?.length, ['disabled', 'preview', 'config', 'pending'].includes(scenario) ? 1 : 2, scenario);
    assert.deepEqual(stdout.match(/^register .*$/gm) ?? [], ['ok', 'ambiguous'].includes(scenario) ? ['register 1000'] : [], scenario);
    assert.doesNotMatch(stdout + stderr, /private-/);
    const request = join(dir, '.autoscale-request.json');
    if (scenario === 'ok' || scenario === 'pending') {
      const files = JSON.parse(await readFile(request, 'utf8'));
      if (scenario === 'ok') assert.equal(JSON.parse(files['.runner']).agentId, 2);
      else assert.deepEqual(files, {});
      await rm(request);
    } else await assert.rejects(readFile(request), { code: 'ENOENT' });
    if (scenario === 'ambiguous') {
      assert.equal(await readFile(join(dir, '.autoscale-reservation.json'), 'utf8'), '{}');
      assert.equal(JSON.parse(await readFile(join(root, '.autoscale-health.json'), 'utf8')).error.kind, 'network');
    }
  }
});
