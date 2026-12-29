// Non-blocking hc refresh lock detection for GET /v1/chains (ADR-0016,
// ADR-0022). Never waits on the lock and never acquires or holds it: it reads
// /proc/locks and the open-fd signature instead.
import fs from 'node:fs';
import path from 'node:path';

function flockWritePidsForInode(locksText, inode) {
  const pids = [];
  for (const line of String(locksText ?? '').split(/\r?\n/)) {
    const trimmed = line.trim();
    if (trimmed === '') continue;
    const parts = trimmed.split(/\s+/);
    if (parts.length < 6) continue;
    if (parts[1] !== 'FLOCK' || parts[3] !== 'WRITE') continue;
    if (!parts[5].endsWith(`:${inode}`)) continue;
    pids.push(parts[4]);
  }
  return pids;
}

function lockTarget(lockFile) {
  try {
    return fs.realpathSync(lockFile);
  } catch {
    return path.resolve(lockFile);
  }
}

function fdInfoHasFlockWrite(fdInfoPath, inode) {
  let text;
  try {
    text = fs.readFileSync(fdInfoPath, 'utf8');
  } catch {
    return false;
  }
  for (const line of text.split(/\r?\n/)) {
    if (!line.trimStart().startsWith('lock:')) continue;
    const parts = line.trim().slice('lock:'.length).trim().split(/\s+/);
    if (parts.length < 6) continue;
    if (parts[1] !== 'FLOCK' || parts[3] !== 'WRITE') continue;
    if (parts[5].endsWith(`:${inode}`)) return true;
  }
  return false;
}

function processHasLockOpen({
  lockFile,
  inode,
  procRoot = '/proc',
  anyOpenFd = false,
} = {}) {
  const target = lockTarget(lockFile);
  let entries;
  try {
    entries = fs.readdirSync(procRoot);
  } catch {
    return false;
  }
  for (const entry of entries) {
    if (!/^[0-9]+$/.test(entry)) continue;
    const fdDir = path.join(procRoot, entry, 'fd');
    let fds;
    try {
      fds = fs.readdirSync(fdDir);
    } catch {
      continue;
    }
    for (const fd of fds) {
      let link;
      try {
        link = fs.readlinkSync(path.join(fdDir, fd));
      } catch {
        continue;
      }
      link = link.replace(/ \(deleted\)$/, '');
      if (link !== target && link !== lockFile) continue;
      if (anyOpenFd) return true;
      if (fdInfoHasFlockWrite(path.join(procRoot, entry, 'fdinfo', fd), inode)) {
        return true;
      }
    }
  }
  return false;
}

// ADR-0016 /proc/locks semantics: a FLOCK WRITE on the lock inode is held.
// A holder whose `flock -x 9` helper exited, or an inherited fd, can be
// missing from /proc/locks; its flock is still visible in fdinfo. When the
// lock file is unreadable, any live open fd is the fallback signature.
export function lockHeldFromProc({
  lockFile,
  inode,
  procRoot = '/proc',
} = {}) {
  let locksText = null;
  try {
    locksText = fs.readFileSync(path.join(procRoot, 'locks'), 'utf8');
  } catch {
    locksText = null;
  }
  if (flockWritePidsForInode(locksText, inode).length > 0) return true;
  let readable = false;
  try {
    fs.accessSync(lockFile, fs.constants.R_OK);
    readable = true;
  } catch {
    readable = false;
  }
  return processHasLockOpen({
    lockFile,
    inode,
    procRoot,
    anyOpenFd: !readable,
  });
}

export async function hcRefreshLockHeld({
  lockFile,
  procRoot = '/proc',
} = {}) {
  if (typeof lockFile !== 'string' || lockFile === '') return false;
  let stat;
  try {
    stat = fs.statSync(lockFile);
  } catch {
    return false;
  }
  if (!stat.isFile()) return false;
  return lockHeldFromProc({ lockFile, inode: stat.ino, procRoot });
}
