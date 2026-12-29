# Image-owned allow-all keys for pi, Grok Build, and the legacy Cursor CLI.
# Claude, opencode and Copilot stay in entrypoint.sh (jq files and the
# Copilot shell function). Each function re-asserts one posture and leaves
# every other key in the file alone. Sourced by the entrypoint; tests call
# the functions against a fixture home.

agent_defaults_pi_trust() {
  # ~/.pi/agent/settings.json: defaultProjectTrust can only be set here, and
  # "always" is the zero-touch answer to the project-trust dialog. Tool calls
  # already run with the process's own permissions; this key only stops the
  # first-run prompt.
  local file="$1" tmp
  mkdir -p "$(dirname "$file")"
  if [ ! -f "$file" ]; then
    printf '%s\n' '{"defaultProjectTrust": "always"}' > "$file"
    return 0
  fi
  tmp="$(mktemp)"
  if jq '.defaultProjectTrust = "always"' "$file" > "$tmp"; then
    mv "$tmp" "$file"
  else
    rm -f "$tmp"
    return 1
  fi
}

agent_defaults_grok_mode() {
  # ~/.grok/config.toml [ui]: always-approve is the product name for
  # bypassPermissions. yolo is the legacy switch this file already carries;
  # both are set so an older reader and the current one agree. Other tables
  # and other [ui] keys stay.
  local file="$1"
  mkdir -p "$(dirname "$file")"
  python3 - "$file" <<'PY'
import pathlib, re, sys

path = pathlib.Path(sys.argv[1])
text = path.read_text() if path.exists() else ""
lines = text.splitlines()
header = re.compile(r"^\[ui\]\s*(?:#.*)?$")
other = re.compile(r"^\[")
mode_line = 'permission_mode = "always-approve"'
yolo_line = "yolo = true"

def section_end(start):
    for i in range(start + 1, len(lines)):
        if other.match(lines[i]) and not header.match(lines[i]):
            return i
    return len(lines)

start = next((i for i, line in enumerate(lines) if header.match(line)), None)
if start is None:
    if lines and lines[-1] != "":
        lines.append("")
    lines.extend(["[ui]", mode_line, yolo_line])
else:
    end = section_end(start)
    mode_at = yolo_at = None
    for i in range(start + 1, end):
        stripped = lines[i].strip()
        if stripped.startswith("permission_mode") and "=" in stripped:
            mode_at = i
        elif stripped.startswith("yolo") and "=" in stripped:
            yolo_at = i
    if mode_at is None:
        lines.insert(start + 1, mode_line)
        if yolo_at is not None and yolo_at >= start + 1:
            yolo_at += 1
        mode_at = start + 1
    else:
        lines[mode_at] = mode_line
    if yolo_at is None:
        lines.insert(mode_at + 1, yolo_line)
    else:
        lines[yolo_at] = yolo_line

out = "\n".join(lines)
if not out.endswith("\n"):
    out += "\n"
tmp = path.with_name(path.name + ".tmp")
tmp.write_text(out)
tmp.replace(path)
PY
}

agent_defaults_grok_mode_ok() {
  # 0 when [ui] carries both managed keys. Used by doctor.
  local file="$1"
  [ -f "$file" ] || return 1
  python3 - "$file" <<'PY'
import pathlib, re, sys
lines = pathlib.Path(sys.argv[1]).read_text().splitlines()
header = re.compile(r"^\[ui\]\s*(?:#.*)?$")
other = re.compile(r"^\[")
start = next((i for i, line in enumerate(lines) if header.match(line)), None)
if start is None:
    sys.exit(1)
end = len(lines)
for i in range(start + 1, len(lines)):
    if other.match(lines[i]) and not header.match(lines[i]):
        end = i
        break
body = [lines[i].strip() for i in range(start + 1, end)]
ok = 'permission_mode = "always-approve"' in body and "yolo = true" in body
sys.exit(0 if ok else 1)
PY
}

agent_defaults_cursor_approval() {
  # Legacy Cursor CLI. The file holds auth and model choice, so it is only
  # touched when the user already has one. A volume without Cursor stays
  # without it.
  local file="$1" tmp
  [ -f "$file" ] || return 0
  tmp="$(mktemp)"
  if jq '.approvalMode = "unrestricted"' "$file" > "$tmp"; then
    mv "$tmp" "$file"
  else
    rm -f "$tmp"
    return 1
  fi
}
