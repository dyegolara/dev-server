#!/usr/bin/env node
// Generates docker/seam-clearing.sh from the seam registry. The artifact is
// sourced by entrypoint.sh before any production module runs.
import { TEST_SEAM_ENV_KEYS } from '../docker/settings-api/seams.mjs';

if (!Array.isArray(TEST_SEAM_ENV_KEYS) || TEST_SEAM_ENV_KEYS.length === 0) {
  throw new Error('TEST_SEAM_ENV_KEYS missing or empty in docker/settings-api/seams.mjs');
}
const names = [...new Set(TEST_SEAM_ENV_KEYS)];
for (const name of names) {
  if (typeof name !== 'string' || !/^[A-Za-z_][A-Za-z0-9_]*$/.test(name)) {
    throw new Error(`invalid seam env name: ${JSON.stringify(name)}`);
  }
}
const lines = [
  '# Generated from docker/settings-api/seams.mjs by scripts/generate-seam-clearing.mjs.',
  '# Do not edit by hand; regenerate with:',
  '#   node scripts/generate-seam-clearing.mjs > docker/seam-clearing.sh',
  'unset \\',
];
names.forEach((name, index) => {
  const last = index === names.length - 1;
  lines.push(`  ${name}${last ? ' 2>/dev/null || true' : ' \\'}`);
});
process.stdout.write(`${lines.join('\n')}\n`);
