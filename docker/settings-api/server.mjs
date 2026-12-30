// Settings API process: node:http + node:sqlite built-ins only.
import http from 'node:http';
import path from 'node:path';
import { timingSafeEqual } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { tokenDigest } from './api-token.mjs';
import { readRevision } from './meta.mjs';
import { sanitizeReason } from './sanitize.mjs';
import { readStatus } from './status-file.mjs';
import { createMcpEndpoint, toolOutcome } from './mcp.mjs';
import { readVersion } from './version.mjs';
import { createHcRefresher } from './refresh.mjs';
import { getSettings } from './settings.mjs';
import { patchSettings } from './patch.mjs';
import { getOptions } from './catalog-options.mjs';
import { handleKeyRequest } from './keys.mjs';
import { publishSessionEnv, runBootSequence } from './publish-env.mjs';
import { ChainsUnavailableError, createChainsService } from './chains.mjs';
import {
  applyRuntimeOptions,
  filterDeployEnv,
  parseRuntimeOptions,
  resolveRuntimeOptions,
} from './runtime.mjs';

export const MAX_BODY_BYTES = 65536;

function presentedToken(req) {
  const header = req.headers.authorization;
  if (typeof header !== 'string') return null;
  const match = /^Bearer[ \t]+(.+)$/i.exec(header);
  return match ? match[1] : null;
}

function tokenMatches(provided, expected) {
  if (!provided || !expected) return false;
  const actual = tokenDigest(provided);
  const wanted = tokenDigest(expected);
  return actual.length === wanted.length && timingSafeEqual(actual, wanted);
}

function readBody(req, limit) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    let tooLarge = false;
    req.on('data', (chunk) => {
      size += chunk.length;
      if (size > limit) {
        tooLarge = true;
        chunks.length = 0;
      } else if (!tooLarge) {
        chunks.push(chunk);
      }
    });
    req.on('end', () => {
      if (tooLarge) {
        const err = new Error('body too large');
        err.code = 'BODY_TOO_LARGE';
        reject(err);
      } else {
        resolve(Buffer.concat(chunks));
      }
    });
    req.on('error', (err) => reject(err));
  });
}

function sendJson(res, status, payload, after) {
  const body = JSON.stringify(payload);
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': Buffer.byteLength(body),
  });
  if (typeof after === 'function') {
    res.end(body, () => {
      setImmediate(() => {
        try {
          after();
        } catch {}
      });
    });
  } else {
    res.end(body);
  }
}

export function createRequestHandler({
  token,
  readToken,
  opened,
  env = process.env,
  options,
  version,
  postCommitHook,
  onSettingsCommitted,
  chains,
}) {
  const log = (message) => console.error(`[settings-api] ${message}`);
  const opts = applyRuntimeOptions(resolveRuntimeOptions(env), options);
  const currentVersion = version ?? readVersion(env, opts);
  const chainsService = chains ?? createChainsService({ env, options: opts, log });
  const getStatus = () => readStatus({ opened, version: currentVersion, env, options: opts });
  // Handler-bound post-commit hook: no module-global mutable state, so
  // handlers and tests sharing a process cannot leak publishes between them.
  const requestPostCommitHook = typeof postCommitHook === 'function'
    ? postCommitHook
    : ({ db }) => publishSessionEnv({ db, env, options: opts, log });
  const callPatchSettings = (body) => patchSettings({
    db: opened.db,
    env,
    options: opts,
    body,
    postCommitHook: requestPostCommitHook,
  });
  const updateSettings = async (body) => {
    if (!opened.ok) {
      const problem = opened.problem || 'settings database unavailable';
      return { status: 503, body: { error: problem, problem } };
    }
    return callPatchSettings(body);
  };
  const databaseUnavailable = () => ({ error: opened.problem, problem: opened.problem });
  // One implementation per read route, shared by REST and MCP: both receive
  // the same status and body, including unavailable-database and
  // chains-unavailable answers.
  const readSettingsResult = () => {
    if (!opened.ok) return { status: 503, body: databaseUnavailable() };
    return { status: 200, body: getSettings(opened.db) };
  };
  const readOptionsResult = async ({ refresh = false } = {}) => {
    if (!opened.ok) return { status: 503, body: databaseUnavailable() };
    return {
      status: 200,
      body: await getOptions({ db: opened.db, env, options: opts, refresh }),
    };
  };
  const readChainsResult = async ({ all = false } = {}) => {
    if (!opened.ok) return { status: 503, body: databaseUnavailable() };
    try {
      return { status: 200, body: await chainsService.listChains({ all }) };
    } catch (err) {
      const problem = err instanceof ChainsUnavailableError
        ? err.problem
        : 'chains unavailable';
      log(`chains unavailable: ${problem}`);
      return { status: 503, body: { error: problem, problem } };
    }
  };
  const toolResponse = (result) => toolOutcome(result.body, result.status >= 400);
  const mcp = createMcpEndpoint({
    version: currentVersion,
    getStatus,
    updateSettings,
    listChains: async (args) => toolResponse(await readChainsResult({ all: args?.all === true })),
    getSettings: async () => toolResponse(readSettingsResult()),
    getOptions: async (args) => toolResponse(await readOptionsResult({ refresh: args?.refresh === true })),
  });
  const scheduleRefresh = () => {
    if (typeof onSettingsCommitted !== 'function') return;
    try {
      onSettingsCommitted();
    } catch (err) {
      log(`refresh scheduling failed: ${sanitizeReason(err)}`);
    }
  };
  // Returns the post-response refresh scheduler only when the revision changed.
  const refreshSchedulerIfRevisionChanged = (beforeRevision) => {
    if (typeof onSettingsCommitted !== 'function') return undefined;
    const revisionChanged = readRevision(opened.db) !== beforeRevision;
    return revisionChanged ? scheduleRefresh : undefined;
  };
  const sendCommitResult = (res, beforeRevision, result) => {
    sendJson(
      res,
      result.status,
      result.body,
      result.status === 200 ? refreshSchedulerIfRevisionChanged(beforeRevision) : undefined
    );
  };
  const sendDatabaseUnavailable = (res) => {
    sendJson(res, 503, databaseUnavailable());
  };
  const handleKeys = async (req, { res, url, parsedBody }) => {
    const beforeRevision = readRevision(opened.db);
    const result = await handleKeyRequest({
      db: opened.db,
      env,
      options: opts,
      method: req.method,
      pathname: url.pathname,
      body: parsedBody,
      postCommitHook: requestPostCommitHook,
    });
    sendCommitResult(res, beforeRevision, result);
  };
  const routes = [
    {
      method: 'GET',
      pathname: '/v1/status',
      access: 'read',
      requiresDb: false,
      handle: async (req, { res }) => sendJson(res, 200, getStatus()),
    },
    {
      method: 'GET',
      pathname: '/v1/settings',
      access: 'read',
      handle: async (req, { res }) => {
        const result = readSettingsResult();
        sendJson(res, result.status, result.body);
      },
    },
    {
      method: 'GET',
      pathname: '/v1/options',
      access: 'read',
      handle: async (req, { res, url }) => {
        const refresh = url.searchParams.get('refresh') === 'true';
        const result = await readOptionsResult({ refresh });
        sendJson(res, result.status, result.body);
      },
    },
    {
      method: 'GET',
      pathname: '/v1/chains',
      access: 'read',
      handle: async (req, { res, url }) => {
        const all = url.searchParams.get('all') === 'true';
        const result = await readChainsResult({ all });
        sendJson(res, result.status, result.body);
      },
    },
    {
      method: 'PATCH',
      pathname: '/v1/settings',
      requiresDb: true,
      handle: async (req, { res, parsedBody }) => {
        const beforeRevision = readRevision(opened.db);
        const result = await callPatchSettings(parsedBody);
        sendCommitResult(res, beforeRevision, result);
      },
    },
    {
      method: 'PUT',
      pathname: '/v1/keys/',
      prefix: true,
      requiresDb: true,
      handle: handleKeys,
    },
    {
      method: 'DELETE',
      pathname: '/v1/keys/',
      prefix: true,
      requiresDb: true,
      handle: handleKeys,
    },
  ];
  const pathMatches = (route, pathname) =>
    route.prefix ? pathname.startsWith(route.pathname) : pathname === route.pathname;
  const accessFor = (req) => {
    const presented = presentedToken(req);
    if (!presented) return null;
    if (tokenMatches(presented, token)) return 'admin';
    if (tokenMatches(presented, readToken)) return 'read';
    return null;
  };
  return async (req, res) => {
    try {
      const url = new URL(req.url || '/', 'http://localhost');
      if (url.pathname === '/mcp' && req.headers.origin !== undefined) {
        sendJson(res, 403, { error: 'forbidden' });
        return;
      }
      const access = accessFor(req);
      if (!access) {
        res.writeHead(401);
        res.end();
        return;
      }
      if (url.pathname === '/mcp') {
        if (req.method !== 'POST') {
          sendJson(res, 405, { error: 'method not allowed' });
          return;
        }
        let raw;
        try {
          raw = await readBody(req, MAX_BODY_BYTES);
        } catch (err) {
          if (err && err.code === 'BODY_TOO_LARGE') {
            sendJson(res, 413, { error: 'request body too large' });
          } else {
            sendJson(res, 400, { error: 'invalid request body' });
          }
          return;
        }
        const parseError = () => ({
          jsonrpc: '2.0',
          id: null,
          error: { code: -32700, message: 'Parse error' },
        });
        if (raw.length === 0) {
          sendJson(res, 400, parseError());
          return;
        }
        let message;
        try {
          message = JSON.parse(raw.toString('utf8'));
        } catch {
          sendJson(res, 400, parseError());
          return;
        }
        const beforeRevision = opened.ok ? readRevision(opened.db) : undefined;
        const response = await mcp.handle({ message, headers: req.headers, access });
        const params = message && typeof message === 'object'
          && message.params && typeof message.params === 'object'
          ? message.params
          : null;
        const updateSucceeded = message && typeof message === 'object'
          && message.method === 'tools/call'
          && params && params.name === 'update_settings'
          && response.body && response.body.result
          && response.body.result.isError !== true;
        const after = beforeRevision !== undefined && updateSucceeded
          ? refreshSchedulerIfRevisionChanged(beforeRevision)
          : undefined;
        if (response.body === undefined) {
          res.writeHead(response.status);
          res.end();
        } else {
          sendJson(res, response.status, response.body, after);
        }
        return;
      }
      const pathRoutes = routes.filter((route) => pathMatches(route, url.pathname));
      const methodRoute = pathRoutes.find((candidate) => candidate.method === req.method);
      if (methodRoute && methodRoute.access !== 'read' && access !== 'admin') {
        sendJson(res, 403, { error: 'forbidden' });
        return;
      }
      let raw;
      try {
        raw = await readBody(req, MAX_BODY_BYTES);
      } catch (err) {
        if (err && err.code === 'BODY_TOO_LARGE') {
          sendJson(res, 413, { error: 'request body too large' });
        } else {
          sendJson(res, 400, { error: 'invalid request body' });
        }
        return;
      }
      let parsedBody;
      if (raw.length > 0) {
        try {
          parsedBody = JSON.parse(raw.toString('utf8'));
        } catch {
          sendJson(res, 400, { error: 'malformed JSON' });
          return;
        }
      }

      const route = methodRoute;
      if (!route) {
        if (pathRoutes.length > 0) sendJson(res, 405, { error: 'method not allowed' });
        else sendJson(res, 404, { error: 'not found' });
        return;
      }
      if (route.requiresDb && !opened.ok) {
        sendDatabaseUnavailable(res);
        return;
      }
      await route.handle(req, { res, url, parsedBody });
    } catch (err) {
      console.error(`[settings-api] request failed: ${sanitizeReason(err)}`);
      if (!res.headersSent) sendJson(res, 500, { error: 'internal error' });
      else {
        try {
          res.end();
        } catch {}
      }
    }
  };
}

// Test and listen overrides exist only as CLI flags; the production
// supervisor starts the server without arguments, so deploy env cannot move
// it off 7322 or change its paths, catalog URL or timeouts.
export function parseListenOptions(argv = []) {
  const options = parseRuntimeOptions(argv);
  return { host: options.host, port: options.port };
}

export function main(env = process.env, argv = process.argv.slice(2)) {
  process.umask(0o077);
  const log = (message) => console.error(`[settings-api] ${message}`);
  const boot = runBootSequence({ argv, env, entry: 'api', log });
  if (boot.stage === 'options' || boot.stage === 'token') {
    process.exitCode = 1;
    return;
  }
  const { options, token, readToken, opened } = boot;
  const { host, port } = options;
  const deployEnv = filterDeployEnv(env);
  const version = readVersion(deployEnv, options);

  let refresher = null;
  if (opened.ok) {
    refresher = createHcRefresher({
      db: opened.db,
      env: deployEnv,
      options,
      log,
    });
  }

  const chains = createChainsService({
    env: deployEnv,
    options,
    log,
  });

  const server = http.createServer(
    createRequestHandler({
      token,
      readToken,
      opened,
      env: deployEnv,
      version,
      chains,
      options,
      onSettingsCommitted: refresher ? () => refresher.schedule() : undefined,
    })
  );
  server.on('error', (err) => {
    console.error(`[settings-api] server error: ${sanitizeReason(err)}`);
    try {
      refresher?.stop();
    } catch {}
    try {
      opened.db?.close();
    } catch {}
    process.exitCode = 1;
  });
  server.listen(port, host, () => {
    const addr = server.address();
    const actualPort = addr && typeof addr === 'object' ? addr.port : port;
    console.log(`[settings-api] listening on ${host}:${actualPort}`);
    try {
      refresher?.recover();
    } catch (err) {
      console.error(`[settings-api] cannot recover hc refresh: ${sanitizeReason(err)}`);
    }
  });

  let stopping = false;
  const shutdown = () => {
    if (stopping) return;
    stopping = true;
    try {
      refresher?.stop();
    } catch {}
    server.close(() => {
      try {
        opened.db?.close();
      } catch {}
      process.exit(0);
    });
    setTimeout(() => {
      try {
        opened.db?.close();
      } catch {}
      process.exit(0);
    }, 1000).unref();
  };
  process.on('SIGTERM', shutdown);
  process.on('SIGINT', shutdown);
}

function isMain() {
  if (!process.argv[1]) return false;
  try {
    return path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
  } catch {
    return false;
  }
}

if (isMain()) main();
