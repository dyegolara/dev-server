// MCP endpoint: stateless 2026-07-28 Streamable HTTP (single JSON responses,
// no sessions, no SSE) with legacy initialize handshakes for 2025-11-25 and
// 2025-06-18. Node built-ins only.

const MODERN_PROTOCOL_VERSION = '2026-07-28';
const LEGACY_PROTOCOL_VERSIONS = ['2025-11-25', '2025-06-18'];
const MCP_PROTOCOL_VERSIONS = [
  MODERN_PROTOCOL_VERSION,
  ...LEGACY_PROTOCOL_VERSIONS,
];

const SERVER_NAME = 'dev-server-settings-api';

export function toolOutcome(data, isError = false) {
  return { data, isError: Boolean(isError) };
}

function typeMatches(value, type) {
  if (type === 'boolean') return typeof value === 'boolean';
  if (type === 'string') return typeof value === 'string';
  if (type === 'number') return typeof value === 'number' && Number.isFinite(value);
  if (type === 'integer') return Number.isInteger(value);
  if (type === 'array') return Array.isArray(value);
  if (type === 'object') return isPlainObject(value);
  if (type === 'null') return value === null;
  return true;
}

function invalidArgument(tool, args) {
  const schema = tool?.inputSchema;
  const properties = schema?.properties;
  if (!isPlainObject(properties)) return null;
  for (const [name, value] of Object.entries(args)) {
    if (!Object.prototype.hasOwnProperty.call(properties, name)) {
      if (schema.additionalProperties === false) return { name, unknown: true };
      continue;
    }
    const type = isPlainObject(properties[name]) ? properties[name].type : undefined;
    if (typeof type === 'string' && !typeMatches(value, type)) {
      return { name, type };
    }
  }
  return null;
}

function header(headers, name) {
  if (!headers || typeof headers !== 'object') return undefined;
  const value = headers[name] ?? headers[name.toLowerCase()];
  if (Array.isArray(value)) return value.join(', ');
  return typeof value === 'string' ? value : undefined;
}

function decodeHeaderValue(value) {
  if (value === undefined) return undefined;
  if (value.startsWith('=?base64?') && value.endsWith('?=')) {
    try {
      return Buffer.from(value.slice(9, -2), 'base64').toString('utf8');
    } catch {
      return null;
    }
  }
  return value;
}

function isPlainObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function isValidRequestId(id) {
  return typeof id === 'string' || (typeof id === 'number' && Number.isFinite(id));
}

function rpcError(id, code, message, { status = 200, data } = {}) {
  const error = { code, message };
  if (data !== undefined) error.data = data;
  return {
    status,
    body: {
      jsonrpc: '2.0',
      id: isValidRequestId(id) ? id : null,
      error,
    },
  };
}

function unsupportedVersion(id, requested) {
  return rpcError(id, -32022, 'Unsupported protocol version', {
    status: 400,
    data: { supported: [...MCP_PROTOCOL_VERSIONS], requested },
  });
}

function headerMismatch(id) {
  return rpcError(id, -32020, 'Header mismatch', { status: 400 });
}

function invalidParams(id, message) {
  return rpcError(id, -32602, message);
}

export function createMcpEndpoint({
  version = '',
  getStatus,
  updateSettings,
  listChains,
  getSettings,
  getOptions,
} = {}) {
  const serverInfo = { name: SERVER_NAME, version: String(version) };
  const tools = [
    {
      name: 'get_status',
      description: 'Read the Settings API status of this dev-server.',
      inputSchema: { type: 'object', properties: {}, additionalProperties: false },
      annotations: { readOnlyHint: true },
      access: 'read',
      call: async () => toolOutcome(await getStatus()),
    },
    {
      name: 'list_chains',
      description: 'List dev-server Chains with their stage and state.',
      inputSchema: {
        type: 'object',
        properties: {
          all: {
            type: 'boolean',
            description: 'Include Chains older than the 7-day window.',
          },
        },
        additionalProperties: false,
      },
      annotations: { readOnlyHint: true },
      access: 'read',
      call: async (args) => listChains(args),
    },
    {
      name: 'get_settings',
      description: 'Read dev-server settings; provider keys show only presence.',
      inputSchema: { type: 'object', properties: {}, additionalProperties: false },
      annotations: { readOnlyHint: true },
      access: 'read',
      call: async () => getSettings(),
    },
    {
      name: 'get_options',
      description: 'Read available stages, agents, providers, models and modes.',
      inputSchema: {
        type: 'object',
        properties: {
          refresh: {
            type: 'boolean',
            description: 'Reload model lists instead of using the cache.',
          },
        },
        additionalProperties: false,
      },
      annotations: { readOnlyHint: true },
      access: 'read',
      call: async (args) => getOptions(args),
    },
    {
      name: 'update_settings',
      description: 'Update Settings API slots with the same validation, revision and publishing as PATCH /v1/settings.',
      inputSchema: {
        type: 'object',
        properties: {
          revision: {
            type: 'integer',
            minimum: 0,
            description: 'Optional current settings revision for optimistic concurrency.',
          },
          stages: {
            type: 'object',
            description: 'Partial slot updates keyed by stage and slot position; null clears a slot.',
            additionalProperties: {
              type: 'object',
              additionalProperties: {
                anyOf: [
                  { type: 'null' },
                  {
                    type: 'object',
                    properties: {
                      agent: { type: 'string' },
                      provider: { type: 'string' },
                      model: { type: ['string', 'null'] },
                      effort: { type: ['string', 'null'] },
                      modes: { type: 'array', items: { type: 'string' } },
                    },
                  },
                ],
              },
            },
          },
        },
        additionalProperties: false,
      },
      annotations: { destructiveHint: true },
      access: 'admin',
      commits: true,
      call: async (args) => {
        const result = await updateSettings(args);
        if (result && result.status === 200) return toolOutcome(result.body);
        const body = isPlainObject(result?.body) ? result.body : { error: 'settings update failed' };
        return toolOutcome(body, true);
      },
    },
  ];

  const publicTool = (tool) => ({
    name: tool.name,
    description: tool.description,
    inputSchema: tool.inputSchema,
    annotations: tool.annotations,
  });
  const toolAllowed = (tool, access) => tool.access !== 'admin' || access === 'admin';
  const toolFor = (name, access) => {
    const found = tools.find((tool) => tool.name === name);
    if (!found || !toolAllowed(found, access)) return null;
    return found;
  };

  const complete = (result) => ({
    resultType: 'complete',
    ...result,
    _meta: {
      ...(result._meta || {}),
      'io.modelcontextprotocol/serverInfo': serverInfo,
    },
  });

  const resultResponse = (id, result, modern) => ({
    status: 200,
    body: {
      jsonrpc: '2.0',
      id,
      result: modern ? complete(result) : result,
    },
  });

  const toolResultResponse = (id, modern, data, isError) =>
    resultResponse(
      id,
      {
        content: [{ type: 'text', text: JSON.stringify(data) }],
        structuredContent: data,
        isError: Boolean(isError),
      },
      modern
    );

  async function handleInitialize(id, message, headers) {
    const params = isPlainObject(message.params) ? message.params : {};
    const requested = params.protocolVersion;
    if (typeof requested !== 'string') {
      return rpcError(id, -32602, 'Invalid params: missing protocolVersion', { status: 400 });
    }
    const headerVersion = header(headers, 'mcp-protocol-version');
    if (headerVersion !== undefined && headerVersion !== requested) {
      return headerMismatch(id);
    }
    // The initialize handshake negotiates down to a supported version.
    const negotiated = LEGACY_PROTOCOL_VERSIONS.includes(requested)
      ? requested
      : LEGACY_PROTOCOL_VERSIONS[0];
    return resultResponse(
      id,
      {
        protocolVersion: negotiated,
        capabilities: { tools: {} },
        serverInfo,
      },
      false
    );
  }

  async function handleToolsList(id, access, modern) {
    const listed = tools.filter((tool) => toolAllowed(tool, access)).map(publicTool);
    const result = { tools: listed };
    if (modern) {
      result.ttlMs = 0;
      result.cacheScope = 'private';
    }
    return resultResponse(id, result, modern);
  }

  async function handleToolsCall(id, message, access, modern) {
    const params = isPlainObject(message.params) ? message.params : null;
    if (!params || typeof params.name !== 'string') {
      return invalidParams(id, 'Invalid params: tools/call requires a tool name');
    }
    const found = tools.find((tool) => tool.name === params.name);
    if (!found) {
      return invalidParams(id, `Unknown tool: ${params.name}`);
    }
    if (!toolAllowed(found, access)) {
      return invalidParams(id, `Tool not available: ${params.name}`);
    }
    if (
      params.arguments !== undefined &&
      (params.arguments === null || typeof params.arguments !== 'object' || Array.isArray(params.arguments))
    ) {
      return invalidParams(id, 'Invalid params: arguments must be an object');
    }
    const args = params.arguments ?? {};
    // Read-only tools reject schema mismatches and unknown arguments at the
    // MCP boundary; update_settings keeps shared PATCH validation as tool errors.
    const badArgument = found.access === 'read' ? invalidArgument(found, args) : null;
    if (badArgument) {
      return invalidParams(
        id,
        badArgument.unknown
          ? `Invalid arguments: unknown argument ${badArgument.name}`
          : `Invalid arguments: ${badArgument.name} must be of type ${badArgument.type}`
      );
    }
    let outcome;
    try {
      outcome = await found.call(args);
    } catch {
      return resultResponse(
        id,
        {
          content: [{ type: 'text', text: 'Tool execution failed' }],
          isError: true,
        },
        modern
      );
    }
    const response = toolResultResponse(id, modern, outcome.data, outcome.isError);
    if (found.commits === true && !outcome.isError) response.settingsCommitted = true;
    return response;
  }

  async function dispatch({ id, message, method, access, modern }) {
    if (method === 'server/discover') {
      if (!modern) {
        return rpcError(id, -32601, 'Method not found', { status: 404 });
      }
      return resultResponse(
        id,
        {
          supportedVersions: [...MCP_PROTOCOL_VERSIONS],
          capabilities: { tools: {} },
          instructions: 'Read the dev-server Settings API state through get_status, list_chains, get_settings and get_options.',
          ttlMs: 0,
          cacheScope: 'private',
        },
        true
      );
    }
    if (method === 'tools/list') {
      return handleToolsList(id, access, modern);
    }
    if (method === 'tools/call') {
      return handleToolsCall(id, message, access, modern);
    }
    return rpcError(id, -32601, 'Method not found', { status: modern ? 404 : 200 });
  }

  async function handle({ message, headers = {}, access }) {
    if (!isPlainObject(message)) {
      return rpcError(null, -32600, 'Invalid Request', { status: 400 });
    }
    if (message.jsonrpc !== '2.0' || typeof message.method !== 'string') {
      return rpcError(message.id, -32600, 'Invalid Request', { status: 400 });
    }
    const hasId = Object.prototype.hasOwnProperty.call(message, 'id');
    if (!hasId) {
      // JSON-RPC notifications get 202 Accepted with no body.
      return { status: 202 };
    }
    const id = message.id;
    if (!isValidRequestId(id)) {
      return rpcError(null, -32600, 'Invalid Request', { status: 400 });
    }
    const method = message.method;
    if (method === 'initialize') {
      return handleInitialize(id, message, headers);
    }

    const params = isPlainObject(message.params) ? message.params : undefined;
    const meta = params && isPlainObject(params._meta) ? params._meta : undefined;
    const metaVersion = meta ? meta['io.modelcontextprotocol/protocolVersion'] : undefined;
    const headerVersion = header(headers, 'mcp-protocol-version');

    if (metaVersion !== undefined) {
      if (typeof metaVersion !== 'string') {
        return rpcError(id, -32602, 'Invalid params: invalid protocolVersion', { status: 400 });
      }
      if (headerVersion === undefined || headerVersion !== metaVersion) {
        return headerMismatch(id);
      }
      if (metaVersion !== MODERN_PROTOCOL_VERSION) {
        return unsupportedVersion(id, metaVersion);
      }
      const clientCapabilities = meta['io.modelcontextprotocol/clientCapabilities'];
      if (!isPlainObject(clientCapabilities)) {
        return rpcError(
          id,
          -32602,
          'Invalid params: missing io.modelcontextprotocol/clientCapabilities',
          { status: 400 }
        );
      }
      if (header(headers, 'mcp-method') !== method) {
        return headerMismatch(id);
      }
      if (method === 'tools/call') {
        const bodyName = params && params.name;
        const headerName = decodeHeaderValue(header(headers, 'mcp-name'));
        if (typeof bodyName !== 'string' || headerName !== bodyName) {
          return headerMismatch(id);
        }
      }
      return dispatch({ id, message, method, access, modern: true });
    }

    if (headerVersion === MODERN_PROTOCOL_VERSION) {
      return rpcError(
        id,
        -32602,
        'Invalid params: missing io.modelcontextprotocol/protocolVersion',
        { status: 400 }
      );
    }
    if (headerVersion !== undefined && !LEGACY_PROTOCOL_VERSIONS.includes(headerVersion)) {
      return unsupportedVersion(id, headerVersion);
    }
    return dispatch({ id, message, method, access, modern: false });
  }

  return { handle };
}
