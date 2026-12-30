// Settings API process: node:http + node:sqlite built-ins only.
import http from 'node:http';
import path from 'node:path';
import { timingSafeEqual } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { tokenDigest } from './api-token.mjs';
import { readRevision } from './meta.mjs';
import { sanitizeReason } from './sanitize.mjs';
import { buildStatus } from './status-file.mjs';
import { readVersion } from './version.mjs';
import { createHcRefresher } from './refresh.mjs';
import { getSettings } from './settings.mjs';
import { patchSettings } from './patch.mjs';
import { getOptions } from './catalog-options.mjs';
import { handleKeyRequest } from './keys.mjs';
import { publishSessionEnv, runBootSequence } from './publish-env.mjs';
import { ChainsUnavailableError, createChainsService } from './chains.mjs';
import {
  DEFAULTS,
  buildRuntimeEnv,
  filterDeployEnv,
  parseRuntimeOptions,
} from './runtime.mjs';

export const DEFAULT_HOST = DEFAULTS.host;
export const DEFAULT_PORT = DEFAULTS.port;
export const MAX_BODY_BYTES = 65536;

function authorized(req, expectedToken) {
  if (!expectedToken) return false;
  const header = req.headers.authorization;
  if (typeof header !== 'string') return false;
  const match = /^Bearer[ \t]+(.+)$/i.exec(header);
  if (!match) return false;
  const provided = tokenDigest(match[1]);
  const expected = tokenDigest(expectedToken);
  return provided.length === expected.length && timingSafeEqual(provided, expected);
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
  opened,
  env = process.env,
  options = {},
  version,
  postCommitHook,
  onSettingsCommitted,
  chains,
}) {
  const log = (message) => console.error(`[settings-api] ${message}`);
  const currentVersion = version ?? readVersion(env, options.versionFile);
  const chainsService = chains ?? createChainsService({ env, log });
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
  // Handler-bound post-commit hook: no module-global mutable state, so
  // handlers and tests sharing a process cannot leak publishes between them.
  const requestPostCommitHook = typeof postCommitHook === 'function'
    ? postCommitHook
    : ({ db }) => publishSessionEnv({
        db,
        env,
        entrypoint: options.entrypoint,
        sessionEnvFile: options.sessionEnvFile,
        maxLine: options.maxLine,
        statusFile: options.statusFile,
        versionFile: options.versionFile,
        log,
      });
  const sendDatabaseUnavailable = (res) => {
    sendJson(res, 503, { error: opened.problem, problem: opened.problem });
  };
  const handleKeys = async (req, { res, url, parsedBody }) => {
    const beforeRevision = readRevision(opened.db);
    const result = await handleKeyRequest({
      db: opened.db,
      method: req.method,
      pathname: url.pathname,
      body: parsedBody,
      maxLine: options.maxLine,
      postCommitHook: requestPostCommitHook,
    });
    sendJson(
      res,
      result.status,
      result.body,
      result.status === 200 ? refreshSchedulerIfRevisionChanged(beforeRevision) : undefined
    );
  };
  const routes = [
    {
      method: 'GET',
      pathname: '/v1/status',
      requiresDb: false,
      handle: async (req, { res }) => {
        if (!opened.ok) {
          sendJson(res, 200, { version: currentVersion, ok: false, problem: opened.problem });
        } else {
          sendJson(res, 200, buildStatus(opened.db, { env, versionFile: options.versionFile }));
        }
      },
    },
    {
      method: 'GET',
      pathname: '/v1/settings',
      requiresDb: true,
      handle: async (req, { res }) => sendJson(res, 200, getSettings(opened.db)),
    },
    {
      method: 'GET',
      pathname: '/v1/options',
      requiresDb: true,
      handle: async (req, { res, url }) => {
        const refresh = url.searchParams.get('refresh') === 'true';
        sendJson(
          res,
          200,
          await getOptions({
            db: opened.db,
            env,
            modelsDevUrl: options.modelsDevUrl,
            cacheTtlMs: options.cacheTtlMs,
            cliTimeoutMs: options.cliTimeoutMs,
            modelsDevTimeoutMs: options.modelsDevTimeoutMs,
            volumeRoot: options.volumeRoot,
            refresh,
          })
        );
      },
    },
    {
      method: 'GET',
      pathname: '/v1/chains',
      requiresDb: true,
      handle: async (req, { res, url }) => {
        const all = url.searchParams.get('all') === 'true';
        try {
          sendJson(res, 200, await chainsService.listChains({ all }));
        } catch (err) {
          const problem = err instanceof ChainsUnavailableError
            ? err.problem
            : 'chains unavailable';
          log(`chains unavailable: ${problem}`);
          sendJson(res, 503, { error: problem, problem });
        }
      },
    },
    {
      method: 'PATCH',
      pathname: '/v1/settings',
      requiresDb: true,
      handle: async (req, { res, parsedBody }) => {
        const beforeRevision = readRevision(opened.db);
        const result = await patchSettings({
          db: opened.db,
          env,
          maxLine: options.maxLine,
          modelsDevUrl: options.modelsDevUrl,
          cacheTtlMs: options.cacheTtlMs,
          cliTimeoutMs: options.cliTimeoutMs,
          modelsDevTimeoutMs: options.modelsDevTimeoutMs,
          volumeRoot: options.volumeRoot,
          body: parsedBody,
          postCommitHook: requestPostCommitHook,
        });
        sendJson(
          res,
          result.status,
          result.body,
          result.status === 200 ? refreshSchedulerIfRevisionChanged(beforeRevision) : undefined
        );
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
  return async (req, res) => {
    try {
      if (!authorized(req, token)) {
        res.writeHead(401);
        res.end();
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

      const url = new URL(req.url || '/', 'http://localhost');
      const pathRoutes = routes.filter((route) => pathMatches(route, url.pathname));
      const route = pathRoutes.find((candidate) => candidate.method === req.method);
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
  const { options, token, opened } = boot;
  const { host, port } = options;
  const boundaryEnv = buildRuntimeEnv(env, options);
  const deployEnv = filterDeployEnv(env);
  const version = readVersion(deployEnv, options.versionFile);

  let refresher = null;
  if (opened.ok) {
    refresher = createHcRefresher({
      db: opened.db,
      env: boundaryEnv,
      sessionEnvFile: options.sessionEnvFile,
      sessionEnvState: options.sessionEnvState,
      hcRefreshLockFile: options.hcRefreshLockFile,
      statusFile: options.statusFile,
      versionFile: options.versionFile,
      log,
    });
  }

  const chains = createChainsService({
    env: boundaryEnv,
    procRoot: options.chainsProcRoot,
    volumeRoot: options.volumeRoot,
    hcRefreshLockFile: options.hcRefreshLockFile,
    testHarness: options.testHarness,
    hcBinary: options.hcBinary,
    cacheTtlMs: options.chainsCacheTtlMs,
    hcTimeoutMs: options.chainsHcTimeoutMs,
    log,
  });

  const server = http.createServer(
    createRequestHandler({
      token,
      opened,
      env: deployEnv,
      version,
      chains,
      options: {
        entrypoint: options.entrypoint,
        sessionEnvFile: options.sessionEnvFile,
        maxLine: options.maxLine,
        statusFile: options.statusFile,
        versionFile: options.versionFile,
        modelsDevUrl: options.modelsDevUrl,
        cacheTtlMs: options.cacheTtlMs,
        cliTimeoutMs: options.cliTimeoutMs,
        modelsDevTimeoutMs: options.modelsDevTimeoutMs,
        volumeRoot: options.volumeRoot,
      },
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
