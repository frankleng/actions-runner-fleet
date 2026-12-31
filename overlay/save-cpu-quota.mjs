// Linux service installation and set-cpu-limit validate the host ceiling.
// Each writer must own its staging file until rename, even if a peer fails.
import fs from 'node:fs';
import path from 'node:path';
import { randomUUID } from 'node:crypto';

const [, , directory, value] = process.argv;
if (!/^\d+$/.test(value) || !Number.isSafeInteger(Number(value)) || Number(value) < 1) {
  throw new Error('Expected a positive whole-number CPU quota');
}
const quota = path.join(directory, '.cpu-quota');
const previous = fs.lstatSync(quota, { throwIfNoEntry: false });
if (previous) {
  if (!previous.isFile()) throw new Error('Expected a regular CPU quota file');
  const flag = fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK;
  if (previous.size <= value.length + 1) {
    const saved = fs.readFileSync(quota, { encoding: 'utf8', flag });
    if (saved === value || saved === `${value}\n`) process.exit(0);
  }
}

const parent = fs.openSync(directory, fs.constants.O_RDONLY | fs.constants.O_DIRECTORY);
const temp = `${quota}.${randomUUID()}`;
let pending = false;
try {
  const fd = fs.openSync(temp, 'wx', 0o600);
  pending = true;
  try {
    fs.writeFileSync(fd, `${value}\n`);
    if (previous) {
      const current = fs.fstatSync(fd);
      if (previous.uid !== current.uid || previous.gid !== current.gid) {
        fs.fchownSync(fd, previous.uid, previous.gid);
      }
    }
    fs.fchmodSync(fd, previous ? previous.mode & 0o777 : 0o600);
    fs.fsyncSync(fd);
  } finally { fs.closeSync(fd); }
  fs.renameSync(temp, quota);
  pending = false;
  // A failed directory sync must surface, but the new complete file is visible.
  fs.fsyncSync(parent);
} finally {
  fs.closeSync(parent);
  if (pending) fs.rmSync(temp, { force: true });
}
