import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';

const writer = fileURLToPath(new URL('../../overlay/save-cpu-quota.mjs', import.meta.url));
const linux = { skip: process.platform !== 'linux' };

function fixture(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'quota-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const file = path.join(dir, '.cpu-quota');
  // Inject failures only in the child process, without hooks in the real writer.
  function save(value, fault = '') {
    const args = [];
    if (fault) {
      const preload = path.join(dir, 'fault.cjs');
      fs.writeFileSync(preload, `const fs = require('node:fs');\n${fault}`);
      args.push('--require', preload);
    }
    return spawnSync(process.execPath, [...args, writer, dir, value], { encoding: 'utf8' });
  }
  return { dir, file, save };
}

test('quota creation is private, changes preserve permissions, repeated saves keep the same file', linux, t => {
  const { file, save } = fixture(t);
  assert.equal(save('100').status, 0);
  assert.equal(fs.statSync(file).mode & 0o777, 0o600);
  fs.chmodSync(file, 0o640);
  fs.linkSync(file, file + '.original');
  assert.equal(save('175').status, 0);
  assert.equal(fs.readFileSync(file + '.original', 'utf8'), '100\n');
  assert.equal(fs.readFileSync(file, 'utf8'), '175\n');
  assert.equal(fs.statSync(file).mode & 0o777, 0o640);
  const saved = fs.statSync(file);
  assert.equal(save('175').status, 0);
  assert.equal(fs.statSync(file).ino, saved.ino);
  assert.equal(fs.statSync(file).mtimeMs, saved.mtimeMs);
});

test('a stopped concurrent writer cannot truncate the quota another writer is publishing', linux, t => {
  const { file, save } = fixture(t);
  fs.writeFileSync(file, '100\n');
  const result = save('175', `
    if (process.argv[3] === '111') {
      fs.writeFileSync = () => process.exit(42); // abandoned just after open
    } else {
      const rename = fs.renameSync;
      fs.renameSync = (from, to) => {
        const child = require('node:child_process').spawnSync(process.execPath,
          ['--require', __filename, process.argv[1], process.argv[2], '111']);
        if (child.status !== 42) throw new Error('second writer did not stop');
        process.stdout.write('interrupted');
        rename(from, to);
      };
    }
  `);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stdout, 'interrupted');
  assert.equal(fs.readFileSync(file, 'utf8'), '175\n');
});

test('an interruption just before publication keeps the old quota and permits a later save', linux, t => {
  const { file, save } = fixture(t);
  fs.writeFileSync(file, '100\n', { mode: 0o600 });
  const stopped = save('175', `fs.renameSync = () => process.kill(process.pid, 'SIGKILL');`);
  assert.equal(stopped.signal, 'SIGKILL');
  assert.equal(fs.readFileSync(file, 'utf8'), '100\n');
  assert.equal(save('150').status, 0);
  assert.equal(fs.readFileSync(file, 'utf8'), '150\n');
});

test('a failed write, file sync or rename keeps the old quota and removes only its own staging file', linux, t => {
  const { dir, file, save } = fixture(t);
  fs.writeFileSync(file, '100\n', { mode: 0o600 });
  fs.writeFileSync(file + '.tmp', 'other writer');
  for (const op of ['writeFileSync', 'fsyncSync', 'renameSync']) {
    const result = save('175', `fs.${op} = () => { throw new Error('injected failure'); };`);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /injected failure/);
    assert.equal(fs.readFileSync(file, 'utf8'), '100\n');
    assert.equal(fs.readFileSync(file + '.tmp', 'utf8'), 'other writer');
    assert.deepEqual(fs.readdirSync(dir).sort(), ['.cpu-quota', '.cpu-quota.tmp', 'fault.cjs']);
  }
});

test('a failed directory sync reports an error after publishing a complete quota', linux, t => {
  const { file, save } = fixture(t);
  fs.writeFileSync(file, '100\n');
  const result = save('175', `
    const sync = fs.fsyncSync;
    fs.fsyncSync = fd => {
      if (fs.fstatSync(fd).isDirectory()) throw new Error('directory sync failed');
      sync(fd);
    };
  `);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /directory sync failed/);
  assert.equal(fs.readFileSync(file, 'utf8'), '175\n');
});

test('a link in place of the saved quota is never followed or replaced', linux, t => {
  const { file, save } = fixture(t);
  fs.writeFileSync(file + '.other', '100\n');
  fs.symlinkSync(file + '.other', file);
  assert.notEqual(save('175').status, 0);
  assert.ok(fs.lstatSync(file).isSymbolicLink());
  assert.equal(fs.readFileSync(file + '.other', 'utf8'), '100\n');
});
