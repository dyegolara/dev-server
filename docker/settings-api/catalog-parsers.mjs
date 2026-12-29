// Parsers for the agent CLI model list outputs. Node built-ins only.

function stripAnsi(text) {
  return String(text ?? '').replace(/\x1b\[[0-9;]*[A-Za-z]/g, '');
}

export function sortUniqueStrings(values) {
  return [...new Set(values)].sort((a, b) => a.localeCompare(b));
}

// `opencode models --standalone` prints one `provider/model` per line.
// The provider is the text before the first `/`; optional `#variant` is not
// part of the catalog id. A `#fast` variant means the `<model>-fast` sibling
// is available. Evidence: opencode 2.6.7 local help/models output.
export function parseOpencodeModels(text) {
  const out = {};
  for (const rawLine of stripAnsi(text).split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line) continue;
    const match = /^([^\s/]+)\/(\S+)$/.exec(line);
    if (!match) continue;
    const provider = match[1];
    const [modelId, ...variants] = match[2].split('#');
    if (!modelId) continue;
    (out[provider] ??= []).push(modelId);
    if (variants.includes('fast') && !modelId.endsWith('-fast')) {
      out[provider].push(`${modelId}-fast`);
    }
  }
  for (const provider of Object.keys(out)) out[provider] = sortUniqueStrings(out[provider]);
  return out;
}

// `pi --list-models` prints a fixed table: provider and model are separate
// columns separated by two or more spaces. Unauth output is "No models
// available." Evidence: pi 1.11.0 dist/cli/list-models.js and scratch run.
export function parsePiModels(text) {
  const out = {};
  for (const rawLine of stripAnsi(text).split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line) continue;
    if (/^No models available/i.test(line)) continue;
    if (/^[-=\s]+$/.test(line)) continue;
    const match = /^(\S+)\s{2,}(\S+)(?:\s{2,}.*)?$/.exec(line);
    if (!match) continue;
    const provider = match[1];
    const modelId = match[2];
    if (provider === 'provider' && modelId === 'model') continue;
    (out[provider] ??= []).push(modelId);
  }
  for (const provider of Object.keys(out)) out[provider] = sortUniqueStrings(out[provider]);
  return out;
}

// `grok models` prints model lines; unauthenticated output only has the
// placeholder `default`. Evidence: grok 2.0.25 scratch run and docs.
export function parseGrokModels(text) {
  const ids = [];
  for (const rawLine of stripAnsi(text).split(/\r?\n/)) {
    const trimmed = rawLine.trim();
    if (!trimmed) continue;
    if (/not authenticated/i.test(trimmed)) continue;
    if (/^default model:/i.test(trimmed)) continue;
    if (/^available models:/i.test(trimmed)) continue;
    if (/^(you|no|not|please|run|use|error|warning)\b/i.test(trimmed)) continue;
    if (trimmed.endsWith(':')) continue;
    const rest = trimmed.replace(/^[*\-•]\s*/, '');
    const token = rest.split(/\s+/)[0].replace(/[(),]+$/g, '');
    if (!/^[A-Za-z0-9][A-Za-z0-9._/:+-]*$/.test(token)) continue;
    if (token.toLowerCase() === 'default') continue;
    ids.push(token);
  }
  return sortUniqueStrings(ids);
}
