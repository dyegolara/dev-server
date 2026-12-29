// Root-owned permissions and atomic writes: temp 0600 in the destination
// directory, fsync, rename, fsync dir.
import { randomBytes } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

export function ownRoot(target) {
  if (typeof process.getuid === 'function' && process.getuid() === 0) {
    try {
      fs.chownSync(target, 0, 0);
    } catch {
      // best effort; the container runs as root and owns the volume
    }
  }
}

export function ensureDir(target, mode) {
  fs.mkdirSync(target, { recursive: true, mode });
  fs.chmodSync(target, mode);
  ownRoot(target);
}

// Atomic write in the destination directory: temp 0600, fsync, rename, fsync dir.
export function atomicWriteFile(filePath, content, { mode = 0o600, dirMode = 0o700 } = {}) {
  const dir = path.dirname(filePath);
  ensureDir(dir, dirMode);
  const tmp = path.join(dir, `.${path.basename(filePath)}.tmp-${process.pid}-${randomBytes(4).toString('hex')}`);
  let fd;
  try {
    fd = fs.openSync(tmp, 'wx', mode);
    fs.writeFileSync(fd, content);
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fd = undefined;
    fs.chmodSync(tmp, mode);
    ownRoot(tmp);
    fs.renameSync(tmp, filePath);
    fs.chmodSync(filePath, mode);
    ownRoot(filePath);
    try {
      const dfd = fs.openSync(dir, 'r');
      try {
        fs.fsyncSync(dfd);
      } finally {
        fs.closeSync(dfd);
      }
    } catch {
      // directory fsync is not supported everywhere
    }
  } catch (err) {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {}
    }
    try {
      fs.unlinkSync(tmp);
    } catch {}
    throw err;
  }
}
