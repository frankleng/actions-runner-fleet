import assert from 'node:assert/strict';
import test from 'node:test';
import { dockerLimits, enforceDockerMemory } from '../lib/runnerctl-docker-memory.mjs';
import { validateConfig } from '../lib/runnerctl-autoscale.mjs';

const GiB = 2 ** 30;
const c = validateConfig({ scope: 'organization', target: 'org', repositories: ['org/app'],
  minRunners: 1, maxRunners: 1, runners: ['one'], runnerGroupId: 1, labels: ['Linux'] });
const registry = 'one\t/kit with spaces/one\ntwo\t/kit/two\n';
const ids = ['a', 'b', 'c', 'd'].map(ch => ch.repeat(64));

test('default Docker bounds and tighter workflow limits', () => {
  assert.equal(c.dockerMemoryGiB, 20);
  assert.deepEqual(dockerLimits(0, 0, 20), { ram: 20 * GiB, combined: 22 * GiB });
  assert.equal(dockerLimits(8 * GiB, 8 * GiB, 20), null);
  assert.equal(dockerLimits(20 * GiB, 22 * GiB, 20), null);
  assert.deepEqual(dockerLimits(30 * GiB, 31 * GiB, 20), { ram: 20 * GiB, combined: 21 * GiB });
  assert.deepEqual(dockerLimits(4 * GiB, -1, 20), { ram: 4 * GiB, combined: 6 * GiB });
  assert.deepEqual(dockerLimits(GiB, 0, 20), { ram: GiB, combined: 2 * GiB });
});

test('only updates the configured runner workspace and preserves stricter caps', async () => {
  const updates = [];
  const rows = ['0 0 "/kit with spaces/one/_work"', '0 0 "/kit/two/_work"',
    '0 0 "/kit with spaces/one/_work/other"', '123456789 123456789 "/kit with spaces/one/_work"'];
  const count = await enforceDockerMemory({ ...c, warmSlots: { one: { dockerGiB: 12 } } }, registry, async args => {
    if (args[0] === 'ps') return ids.join('\n');
    if (args[0] === 'inspect') return args.at(-1) + ' ' + rows[ids.indexOf(args.at(-1))];
    updates.push(args);
  });
  assert.equal(count, 1);
  assert.deepEqual(updates, [['update', '--memory', String(12 * GiB), '--memory-swap', String(14 * GiB), ids[0]]]);
});

test('a container disappearing during inspection cannot block the next job', async () => {
  const updated = [];
  await assert.rejects(enforceDockerMemory(c, registry, async args => {
    if (args[0] === 'ps') return ids.slice(0, 2).join('\n');
    if (args.at(-1) === ids[0]) throw new Error('gone');
    if (args[0] === 'inspect') return ids[1] + ' 0 0 "/kit with spaces/one/_work"';
    updated.push(args.at(-1));
  }), /incomplete/);
  assert.deepEqual(updated, [ids[1]]);
});
