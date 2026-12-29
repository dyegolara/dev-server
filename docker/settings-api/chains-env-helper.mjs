// Stage environment helper for GET /v1/chains: runs as the dev user when the
// API is root, reads /proc/<pid>/environ for the requested Stage processes
// once per snapshot and returns only allowlisted slot variables. Node
// built-ins only; no other variable crosses to the API process.
import fs from 'node:fs';
import path from 'node:path';
import { parseAllowedEnv } from './chains-env.mjs';

function readOne(procRoot, pid) {
  let raw;
  try {
    raw = fs.readFileSync(path.join(procRoot, String(pid), 'environ'), 'utf8');
  } catch (err) {
    const code = err && err.code;
    if (code === 'EACCES' || code === 'EPERM') return { status: 'refused' };
    if (code === 'ENOENT' || code === 'ESRCH' || code === 'ENOTDIR') {
      return { status: 'missing' };
    }
    return { status: 'error' };
  }
  const values = parseAllowedEnv(raw);
  const env = {};
  for (const [name, value] of values) env[name] = value;
  return { status: 'ok', env };
}

function main() {
  const [procRootArg, ...pidArgs] = process.argv.slice(2);
  const procRoot = procRootArg || '/proc';
  const results = {};
  for (const rawPid of pidArgs) {
    if (!/^[1-9][0-9]*$/.test(rawPid)) continue;
    const pid = Number.parseInt(rawPid, 10);
    if (!Number.isInteger(pid) || pid <= 0) continue;
    results[String(pid)] = readOne(procRoot, pid);
  }
  process.stdout.write(JSON.stringify(results));
}

try {
  main();
} catch {
  process.exitCode = 1;
}
