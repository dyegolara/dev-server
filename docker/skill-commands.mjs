#!/usr/bin/env node
// Generate OpenCode command definitions for every eligible baked skill.
//
// OpenCode discovers every SKILL.md, but its Agent Client Protocol surface only
// advertises commands. Kepler's global-skills list reads those commands, so a
// skill that is not a command is invisible in the composer (and never
// suggested). This generator turns each eligible baked skill into one command
// whose description is the skill's own description and whose template loads
// the skill by name. Eligible means a non-empty description and a
// command-shaped id (^[a-z0-9][a-z0-9._-]*$, case-insensitive); an ineligible
// skill is skipped with a warning naming it and the reason, and the build
// still succeeds (ADR-0012). The entrypoint merges the result into the user's
// OpenCode config as an image-owned key (see ADR-0010).
//
// Usage: node skill-commands.mjs [skill-root] [output-file]
//   default root:   /opt/skill-packs
//   default output: stdout
import fs from "node:fs";
import path from "node:path";

const root = process.argv[2] ?? "/opt/skill-packs";
const output = process.argv[3] ?? null;

// Leaf-shaped walk: a directory that contains SKILL.md is a skill, and the
// generator does not look for skills inside a skill. The skill tool loads the
// root SKILL.md, so it alone describes the command; a vendored nested copy
// (the auth skills ship their repo) is not a second candidate (ADR-0012).
function findSkillFiles(dir) {
  const entries = fs.readdirSync(dir, { withFileTypes: true });
  if (entries.some((entry) => entry.isFile() && entry.name === "SKILL.md")) {
    return [path.join(dir, "SKILL.md")];
  }
  const found = [];
  for (const entry of entries) {
    if (entry.isDirectory()) found.push(...findSkillFiles(path.join(dir, entry.name)));
  }
  return found;
}

// Minimal YAML frontmatter reader for the fields this repo needs. Skill
// descriptions are single-line scalars (quoted or plain); literal/folded
// blocks are handled so a future skill cannot silently lose its description.
function frontmatter(text) {
  const match = /^---\r?\n([\s\S]*?)\r?\n---\r?\n?/.exec(text);
  if (!match) return {};
  const lines = match[1].split(/\r?\n/);
  const fields = {};
  for (let i = 0; i < lines.length; i += 1) {
    const kv = /^([A-Za-z0-9_.-]+):(.*)$/.exec(lines[i]);
    if (!kv) continue;
    const key = kv[1];
    let value = kv[2].trim();
    if (/^[|>][+-]?$/.test(value)) {
      const folded = value.startsWith(">");
      const parts = [];
      while (i + 1 < lines.length && (/^\s+/.test(lines[i + 1]) || lines[i + 1] === "")) {
        i += 1;
        parts.push(lines[i].replace(/^[ \t]+/, ""));
      }
      fields[key] = folded
        ? parts.join(" ").replace(/\s+/g, " ").trim()
        : parts.join("\n").trim();
      continue;
    }
    if (value.startsWith('"')) {
      try {
        fields[key] = JSON.parse(value);
        continue;
      } catch {
        // fall through to the quote-stripping fallback
      }
    }
    if (/^["'].*["']$/.test(value)) value = value.slice(1, -1);
    fields[key] = value;
  }
  return fields;
}

const commandId = /^[a-z0-9][a-z0-9._-]*$/i;
const commands = {};
const fileById = new Map();
for (const file of findSkillFiles(root).sort()) {
  const id = path.basename(path.dirname(file));
  if (!commandId.test(id)) {
    console.error(`skill commands: skipping "${id}" (${file}): id is not command-shaped`);
    continue;
  }
  const fields = frontmatter(fs.readFileSync(file, "utf8").replace(/^\uFEFF/, ""));
  const description = (fields.description ?? "").trim();
  // A skill without a description cannot honour "description = the skill's own
  // description"; skipping it with a warning keeps ineligibility visible
  // without turning upstream skill hygiene into a build gate (ADR-0012).
  if (!description) {
    console.error(`skill commands: skipping "${id}" (${file}): description is empty`);
    continue;
  }
  if (fileById.has(id)) {
    // The duplicate is an identity/path ambiguity, named even when the copies
    // are byte-identical; the last sorted path wins deterministically.
    console.error(`skill commands: duplicate id "${id}": ${fileById.get(id)} and ${file}; keeping the last sorted path`);
  }
  fileById.set(id, file);
  commands[id] = {
    description,
    template: `Load the "${id}" skill with the skill tool, then follow its instructions.\n\n$ARGUMENTS`,
  };
}

// Code-unit order, not `localeCompare`: command ids are ASCII, so this is
// codepoint order, and the same skills must produce the same registry key
// order on any build host. A locale-sensitive comparison would follow the
// host's collation and reorder the shipped registry.
function byCodepoint([a], [b]) {
  if (a < b) return -1;
  return a > b ? 1 : 0;
}

const json = `${JSON.stringify(Object.fromEntries(Object.entries(commands).sort(byCodepoint)), null, 2)}\n`;
if (output) {
  fs.writeFileSync(output, json);
  console.error(`skill commands: ${Object.keys(commands).length} command(s) from ${root}`);
} else {
  process.stdout.write(json);
}
