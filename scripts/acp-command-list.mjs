#!/usr/bin/env node
// Print the commands a fresh OpenCode ACP session advertises, as a JSON array
// of names. The command surface is the seam Kepler's global-skills list reads
// (ADR-0010): skills are not enough, the session must advertise commands.
// OpenCode is the only adapter in scope and sends the commands as a
// session/update available_commands_update notification; a session/new result
// is checked for errors only.
//
// Usage: node acp-command-list.mjs [cwd]
//   OPENCODE_BIN overrides the binary (default: opencode)
//   ACP_TIMEOUT_MS overrides the wait (default: 30000)
import { spawn } from "node:child_process";

const cwd = process.argv[2] ?? process.cwd();
const bin = process.env.OPENCODE_BIN ?? "opencode";
const timeoutMs = Number(process.env.ACP_TIMEOUT_MS ?? 30000);

const child = spawn(bin, ["acp"], { stdio: ["pipe", "pipe", "pipe"], env: process.env });
let buffer = "";
let settled = false;

function finish(code, payload) {
  if (settled) return;
  settled = true;
  if (payload !== undefined) process.stdout.write(`${JSON.stringify(payload)}\n`);
  child.kill("SIGTERM");
  process.exit(code);
}

const timer = setTimeout(() => {
  process.stderr.write(`acp-command-list: no available_commands_update within ${timeoutMs}ms\n`);
  finish(2);
}, timeoutMs);

function send(message) {
  child.stdin.write(`${JSON.stringify(message)}\n`);
}

child.on("error", (error) => {
  process.stderr.write(`acp-command-list: cannot start ${bin}: ${error.message}\n`);
  finish(2);
});
child.stderr.on("data", (chunk) => process.stderr.write(chunk));

child.stdout.on("data", (chunk) => {
  buffer += chunk.toString();
  let newline;
  while ((newline = buffer.indexOf("\n")) >= 0) {
    const line = buffer.slice(0, newline).trim();
    buffer = buffer.slice(newline + 1);
    if (!line) continue;
    let message;
    try {
      message = JSON.parse(line);
    } catch {
      continue;
    }
    if (message.id === 1) {
      if (message.error) {
        process.stderr.write(`acp-command-list: initialize failed: ${JSON.stringify(message.error)}\n`);
        finish(2);
        return;
      }
      send({ jsonrpc: "2.0", id: 2, method: "session/new", params: { cwd, mcpServers: [] } });
    } else if (message.id === 2) {
      if (message.error) {
        process.stderr.write(`acp-command-list: session/new failed: ${JSON.stringify(message.error)}\n`);
        finish(2);
        return;
      }
    } else if (message.method === "session/update") {
      const update = message.params?.update;
      if (update?.sessionUpdate === "available_commands_update" && Array.isArray(update.availableCommands)) {
        clearTimeout(timer);
        finish(0, update.availableCommands.map((command) => command.name));
      }
    }
  }
});

send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1, clientCapabilities: {} } });
