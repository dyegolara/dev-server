// Terminal output and stalled-marker evidence for GET /v1/chains states.
// Raw output, marker free text, resume commands and handoff paths stay here;
// only fixed categorical problem strings leave this module.
import fs from 'node:fs';
import path from 'node:path';
import { STAGES, stageFromKebab } from './catalog.mjs';

const CATALOG_STAGES = new Set(STAGES);
const ANSI_PATTERN = /\u001B(?:\[[0-?]*[ -/]*[@-~]|\][^\u0007\u001B]*(?:\u0007|\u001B\\))/g;
const ISO_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/;
const SENTINEL_RE = /^CHAIN-STAGE-START: chain #(\d+) (\S+)$/;
const WAITING_RE = /^WAITING: chain #(\d+) (\S+) on (\S+) usage limit until (\S+)$/;
const GAVE_UP_RE = /^FAILED: chain #(\d+) (\S+) gave up on provider '([^']*)'$/;
const LAUNCH_ERROR_RE = /^FAILED: launch error:(.*)$/;
const GENERIC_PROBLEM = 'stage failed';
const MAX_PROBLEM_LENGTH = 300;

export function normalizeStage(value) {
  if (typeof value !== 'string') return null;
  const token = value.trim();
  if (token === '') return null;
  const kebabStage = stageFromKebab(token);
  if (kebabStage !== null) return kebabStage;
  if (CATALOG_STAGES.has(token)) return token;
  return null;
}

export function stripTerminalAnsi(text) {
  return String(text ?? '').replace(ANSI_PATTERN, '');
}

function parseSpec(value) {
  if (!/^\d+$/.test(String(value ?? ''))) return null;
  const parsed = Number.parseInt(String(value), 10);
  return Number.isInteger(parsed) ? parsed : null;
}

function isValidIso(value) {
  if (typeof value !== 'string' || !ISO_RE.test(value)) return false;
  return Number.isFinite(Date.parse(value));
}

// Maps arbitrary reason text to a fixed short category. The input is never
// returned, so a planted prompt, key or free-text marker reason cannot leak.
function classifyProblemText(value) {
  const text = typeof value === 'string' ? value : '';
  if (/usage[-_\s]?limit|rate[-_\s]?limit/i.test(text)) return 'usage limit';
  if (/retr(?:y|ies)[-_\s]?exhausted|after\s+\d+\s+attempts/i.test(text)) return 'retries exhausted';
  if (/name[_\s-]*taken|already\s+named|name.*in\s+use/i.test(text)) return 'terminal name taken';
  if (/gave\s+up|give\s+up/i.test(text)) return 'stage gave up';
  return null;
}

function safeProblem(value) {
  const problem = typeof value === 'string' ? value.trim() : '';
  if (problem !== '' && problem.length <= MAX_PROBLEM_LENGTH) return problem;
  return GENERIC_PROBLEM;
}

export function hasStageStartLine(text, { spec, stage } = {}) {
  const wantSpec = parseSpec(spec);
  const wantStage = normalizeStage(stage);
  if (wantSpec === null || wantStage === null) return false;
  const lines = stripTerminalAnsi(text)
    .split('\n')
    .map((line) => line.replace(/\r/g, '').trim());
  for (const line of lines) {
    const match = SENTINEL_RE.exec(line);
    if (!match) continue;
    if (
      Number.parseInt(match[1], 10) === wantSpec
      && normalizeStage(match[2]) === wantStage
    ) {
      return true;
    }
  }
  return false;
}

export function parseTerminalOutput(text, { spec, stage } = {}) {
  const wantSpec = parseSpec(spec);
  const wantStage = normalizeStage(stage);
  const lines = stripTerminalAnsi(text)
    .split('\n')
    .map((line) => line.replace(/\r/g, '').trim());
  let sentinelIndex = -1;
  for (let i = 0; i < lines.length; i += 1) {
    const match = SENTINEL_RE.exec(lines[i]);
    if (!match) continue;
    if (
      wantSpec !== null
      && wantStage !== null
      && Number.parseInt(match[1], 10) === wantSpec
      && normalizeStage(match[2]) === wantStage
    ) {
      sentinelIndex = i;
    }
  }
  const start = sentinelIndex >= 0 ? sentinelIndex + 1 : 0;
  // A WAITING line only reports the current wait when it is the last
  // meaningful line after the latest Stage sentinel; later output means the
  // wait ended.
  let lastMeaningful = -1;
  for (let i = start; i < lines.length; i += 1) {
    if (lines[i] !== '') lastMeaningful = i;
  }
  let waitingUntil = null;
  let failed = false;
  let gaveUp = false;
  let launchErrorText = null;
  for (let i = start; i < lines.length; i += 1) {
    const line = lines[i];
    const waiting = WAITING_RE.exec(line);
    if (waiting) {
      if (
        i === lastMeaningful
        && wantSpec !== null
        && wantStage !== null
        && Number.parseInt(waiting[1], 10) === wantSpec
        && normalizeStage(waiting[2]) === wantStage
      ) {
        waitingUntil = isValidIso(waiting[4]) ? waiting[4] : null;
      }
      continue;
    }
    const gaveUpMatch = GAVE_UP_RE.exec(line);
    if (gaveUpMatch) {
      if (
        wantSpec !== null
        && wantStage !== null
        && Number.parseInt(gaveUpMatch[1], 10) === wantSpec
        && normalizeStage(gaveUpMatch[2]) === wantStage
      ) {
        failed = true;
        gaveUp = true;
      }
      continue;
    }
    const launchError = LAUNCH_ERROR_RE.exec(line);
    if (launchError) {
      failed = true;
      launchErrorText = launchError[1] ?? '';
    }
  }
  let problem = null;
  if (failed) {
    const classified = launchErrorText === null ? null : classifyProblemText(launchErrorText);
    if (classified === 'usage limit' || classified === 'retries exhausted' || classified === 'terminal name taken') {
      problem = classified;
    } else if (launchErrorText !== null) {
      problem = 'launch failed';
    } else if (gaveUp) {
      problem = 'stage gave up';
    } else {
      problem = GENERIC_PROBLEM;
    }
    problem = safeProblem(problem);
    waitingUntil = null;
  }
  return { failed, problem, waitingUntil };
}

export function stalledMarkerPath(worktree, spec) {
  return path.join(String(worktree), '.scratch', 'software-factory', `stalled-${spec}.json`);
}

export function readStalledMarker({ worktree, spec, stage, stageStartedMs } = {}) {
  const ignored = { failed: false, problem: null };
  if (typeof worktree !== 'string' || worktree === '') return ignored;
  if (typeof spec !== 'number' || !Number.isFinite(spec)) return ignored;
  if (!Number.isFinite(stageStartedMs)) return ignored;
  const wantStage = normalizeStage(stage);
  if (wantStage === null) return ignored;
  const markerPath = stalledMarkerPath(worktree, spec);
  let raw;
  try {
    const stat = fs.statSync(markerPath);
    if (!stat.isFile() || stat.size > 1024 * 1024) return ignored;
    raw = fs.readFileSync(markerPath, 'utf8');
  } catch {
    return ignored;
  }
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return ignored;
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return ignored;
  if (normalizeStage(parsed.stage) !== wantStage) return ignored;
  if (typeof parsed.at !== 'string') return ignored;
  const atMs = Date.parse(parsed.at);
  if (!Number.isFinite(atMs) || atMs <= stageStartedMs) return ignored;
  let problem = classifyProblemText(parsed.reason);
  if (problem === null) problem = GENERIC_PROBLEM;
  return { failed: true, problem: safeProblem(problem) };
}
