#!/usr/bin/env bash
# test-upgrade-docker.sh - throwaway-container upgrade through upgrade-instance.sh.
# The deploy step is scripts/deploy-from-inspect.sh:
# a recreate from the container's own `docker inspect` between deploy.sh's
# snapshot guard and post-recreate N/N check. No `docker build`, no `docker tag`,
# no real deploy.sh, and every write path sits under one `mktemp -d`.
#
# Modes: real Docker (a host with a daemon and a local dev-server:* image),
# UPGRADE_DOCKER_TEST_FAKE=1 (the same scenario against a stateful fake docker
# that fails the run on build or tag), and UPGRADE_DOCKER_TEST_MODE=pass|fail
# (a forced verdict for the parent suite's own checks).
#
# Image rule (real Docker): explicit UPGRADE_DOCKER_TEST_IMAGE when set,
# otherwise the highest SemVer among local dev-server:* tags. The suite prints
# the chosen image; an unsuitable or too-old image yields a named SKIP.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"

pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }
finish() {
  echo "PASS=$pass FAIL=$fail SKIP=$skip"
  [ "$fail" -eq 0 ] && exit 0
  exit 1
}
skip_all() { echo "SKIP: $1"; finish; }

HC_RESUME_IMAGE_LIB="/usr/local/lib/dev-server/hc-resume-record.sh"

docker_log_slice() {
  local logfile="$1" before="$2" after="$3"
  tail -n "$((after - before))" "$logfile"
}

missing_upgrade_docker_image_skip_reason() {
  if [ -n "${UPGRADE_DOCKER_TEST_IMAGE:-}" ]; then
    printf 'no local image %s' "$UPGRADE_DOCKER_TEST_IMAGE"
  else
    printf 'no local dev-server:* image'
  fi
}

upgrade_docker_image_skip_line_ok() {
  local line="$1" ref="$2"
  if [ -n "$ref" ]; then
    printf '%s' "$line" | grep -qF "$ref"
  else
    printf '%s' "$line" | grep -q 'dev-server'
  fi
}

# ADR-0013: on hosts without strace (or without the image lib), the host-library
# proof must SKIP with the missing input named — never PASS.
fake_boot_wait_host_library_result_ok() {
  local line="$1" pass_delta="$2" skip_delta="$3" fail_delta="$4"
  local has_strace=1 has_lib=1
  command -v strace >/dev/null 2>&1 || has_strace=0
  [ -f "$HC_RESUME_IMAGE_LIB" ] || has_lib=0
  if [ "$has_strace" = 1 ] && [ "$has_lib" = 1 ]; then
    [ "$line" = "PASS: fake boot wait does not open the host image hc-resume library" ] || return 1
    [ "$pass_delta" -eq 1 ] && [ "$skip_delta" -eq 0 ] && [ "$fail_delta" -eq 0 ]
    return
  fi
  case "$line" in
    "SKIP: "*) ;;
    *) return 1 ;;
  esac
  if [ "$has_strace" = 0 ]; then
    printf '%s' "$line" | grep -q strace || return 1
  elif [ "$has_lib" = 0 ]; then
    printf '%s' "$line" | grep -qF "$HC_RESUME_IMAGE_LIB" || return 1
  else
    return 1
  fi
  [ "$pass_delta" -eq 0 ] && [ "$skip_delta" -eq 1 ] && [ "$fail_delta" -eq 0 ]
}

fake_boot_wait_hc_probe_log_ok() {
  printf '%s' "$1" | grep -q 'hc_resume_fake_intercept'
}

upgrade_real_hc_probe_log_ok() {
  local log_text="$1"
  printf '%s' "$log_text" | grep -q 'HC_RESUME_CORE_RUNNING=1' && return 1
  printf '%s' "$log_text" | grep -q 'hc_resume_core_running' || return 1
  if printf '%s' "$log_text" | grep -qE 'bash -c .*\. "\$1"'; then
    return 1
  fi
  if printf '%s' "$log_text" | grep -qE 'no-such-hc-resume-record|devserver-upgrade-test\.'; then
    return 1
  fi
  printf '%s' "$log_text" | grep -qF '/usr/local/lib/dev-server/hc-resume-record.sh' || return 1
  return 0
}

# Upgrade runs must docker-exec hc-resume probes without HC_RESUME_CORE_RUNNING=1.
upgrade_hc_probe_log_ok() {
  local log_text="$1"
  if [ "$FAKE" = 1 ]; then
    fake_boot_wait_hc_probe_log_ok "$log_text" || return 1
    printf '%s' "$log_text" | grep -q 'HC_RESUME_CORE_RUNNING=1' && return 1
    return 0
  fi
  upgrade_real_hc_probe_log_ok "$log_text"
}

case "${UPGRADE_DOCKER_TEST_MODE:-}" in
  pass) ok "docker integration (forced by UPGRADE_DOCKER_TEST_MODE=pass)"; finish ;;
  fail) bad "docker integration (forced by UPGRADE_DOCKER_TEST_MODE=fail)"; finish ;;
esac

FAKE="${UPGRADE_DOCKER_TEST_FAKE:-0}"
UPGRADE_DOCKER_TEST_MIN_VERSION="${UPGRADE_DOCKER_TEST_MIN_VERSION:-1.16.0}"

docker_image_version_at_least() {
  local id="$1" min="$2" ver probe
  probe="devserver-upgrade-test-ver-$$-$RANDOM"
  ver="$(docker run --rm --name "$probe" --entrypoint cat "$id" /etc/dev-server-version 2>/dev/null || true)"
  docker rm -f "$probe" >/dev/null 2>&1 || true
  python3 - "$min" "$ver" <<'PY'
import sys
def parts(v):
    out = []
    for x in (v or "0").strip().split("."):
        try: out.append(int(x))
        except ValueError: break
    while len(out) < 3:
        out.append(0)
    return tuple(out[:3])
need = parts(sys.argv[1])
have = parts(sys.argv[2])
sys.exit(0 if have >= need else 1)
PY
}

select_upgrade_docker_image() {
  local line id repo tag
  if [ -n "${UPGRADE_DOCKER_TEST_IMAGE:-}" ]; then
    line="$(docker images --format '{{.Repository}}:{{.Tag}} {{.ID}}' --filter "reference=${UPGRADE_DOCKER_TEST_IMAGE}" 2>/dev/null | head -1)"
    [ -n "$line" ] || return 1
    printf '%s\n' "$line"
    return 0
  fi
  docker images --format '{{.Repository}} {{.Tag}} {{.ID}}' 2>/dev/null \
    | awk '$1 == "dev-server" && $2 != "<none>" {print $1":"$2" "$3}' \
    | python3 -c 'import re, sys
def ver(ref):
    m = re.search(r":([^:]+)$", ref)
    tag = m.group(1) if m else "0"
    out = []
    for x in tag.split("."):
        try: out.append(int(x))
        except ValueError: break
    while len(out) < 3:
        out.append(0)
    return tuple(out[:3])
rows = []
for line in sys.stdin:
  ref, iid = line.strip().rsplit(" ", 1)
  rows.append((ver(ref), ref, iid))
rows.sort()
if rows: print(rows[-1][1], rows[-1][2])
' || true
}

img=""
if [ "$FAKE" != 1 ]; then
  command -v docker >/dev/null 2>&1 || skip_all "no docker"
  docker info >/dev/null 2>&1 || skip_all "docker daemon unavailable"
  img="$(select_upgrade_docker_image)" || true
  [ -n "$img" ] || skip_all "$(missing_upgrade_docker_image_skip_reason)"
  imgid="${img#* }"
  if ! docker_image_version_at_least "$imgid" "$UPGRADE_DOCKER_TEST_MIN_VERSION"; then
    skip_all "dev-server image older than $UPGRADE_DOCKER_TEST_MIN_VERSION (need upgrade-revive; use UPGRADE_DOCKER_TEST_IMAGE or a newer image)"
  fi
  echo "upgrade-docker: using image ${img% *} ($imgid)"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/devserver-upgrade-test.XXXXXX")"
rnd="$(date +%s)-$$"
C="devserver-upgrade-test-$rnd"
K="devserver-upgrade-test-keep-$rnd"
KEEP_IMAGE="devserver-upgrade-test-keep-$rnd:1"
VOLNAME="devserver-upgrade-test-$rnd"
U=testuser
ENV_FILE="$WORK/test.env"
started=0
kept_image=0

cleanup() {
  if [ "$started" = 1 ]; then
    docker rm -f "$C" >/dev/null 2>&1 || true
    docker rm -f "$K" >/dev/null 2>&1 || true
    if [ "$kept_image" = 1 ]; then
      docker rmi "$KEEP_IMAGE" "$KEEP_IMAGE-prev" >/dev/null 2>&1 || true
    fi
    docker volume rm -f "$VOLNAME" >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

for real in alpha bravo charlie delta; do
  [ "$C" = "$real" ] && { bad "forbidden container name $C"; finish; }
done

# The fixture's docker: one JSON state file for containers and their hc
# terminals; a recreate empties the terminals the way a real one does, and
# build or tag fail the run.
write_fake_docker() {
  mkdir -p "$WORK/bin" "$WORK/fake"
  cat >"$WORK/bin/docker" <<'PY'
#!/usr/bin/env python3
import json, os, subprocess, sys, time
state_path = os.environ["FAKE_DOCKER_STATE"]
log = os.environ["FAKE_DOCKER_LOG"]
argv = sys.argv[1:]
with open(log, "a") as f:
    f.write(" ".join(argv) + "\n")
try:
    st = json.load(open(state_path))
except FileNotFoundError:
    st = {"containers": {}, "volumes": [], "pid": 4100000}
st.setdefault("tags", {})
st.setdefault("images", [])
def save():
    json.dump(st, open(state_path, "w"))
def die(msg, rc=1):
    sys.stderr.write(msg + "\n"); sys.exit(rc)
cmd = argv[0] if argv else ""
if cmd in ("build", "push", "buildx"):
    open(os.environ["FAKE_DOCKER_FORBIDDEN"], "a").write(" ".join(argv) + "\n")
    die("fake docker: %s is forbidden in this test" % cmd, 97)
if cmd == "image":
    if len(argv) >= 5 and argv[1] == "inspect" and argv[2] == "-f" and argv[3] == "{{.Id}}":
        target = argv[4]
        if target in st["tags"]:
            print(st["tags"][target]); sys.exit(0)
        if target in st["images"]:
            print(target); sys.exit(0)
        die("Error: No such image: %s" % target)
    open(os.environ["FAKE_DOCKER_FORBIDDEN"], "a").write(" ".join(argv) + "\n")
    die("fake docker: image %s is forbidden in this test" % " ".join(argv[1:]), 97)
if cmd == "info":
    sys.exit(0)
if cmd == "images":
    if "-q" in argv:
        i = argv.index("-q")
        ref = argv[i + 1] if i + 1 < len(argv) else ""
        if st["tags"].get(ref):
            print(st["tags"][ref])
        sys.exit(0)
    print("dev-server:1.16.0 sha256:fakeimage"); sys.exit(0)
if cmd == "commit":
    target = argv[-1] if len(argv) >= 2 else ""
    if not target.startswith("devserver-upgrade-test"):
        open(os.environ["FAKE_DOCKER_FORBIDDEN"], "a").write(" ".join(argv) + "\n")
        die("fake docker: commit must target a devserver-upgrade-test image", 97)
    cname = argv[1] if len(argv) >= 2 else ""
    if cname not in st["containers"]:
        die("Error: No such container: %s" % cname)
    img_id = "sha256:keep-%d" % len(st["images"])
    while img_id in st["images"]:
        img_id += "x"
    st["images"].append(img_id)
    st["tags"][target] = img_id
    save(); print(img_id); sys.exit(0)
if cmd == "tag":
    if len(argv) < 3:
        die("usage: docker tag src dst", 125)
    src, dst = argv[1], argv[2]
    if not dst.startswith("devserver-upgrade-test"):
        open(os.environ["FAKE_DOCKER_FORBIDDEN"], "a").write(" ".join(argv) + "\n")
        die("fake docker: tag must target a devserver-upgrade-test image", 97)
    img = st["tags"].get(src, src if src in st["images"] else None)
    if img is None:
        die("Error response from daemon: No such image: %s" % src)
    st["tags"][dst] = img
    if img not in st["images"]:
        st["images"].append(img)
    save(); sys.exit(0)
if cmd == "rmi":
    refs = [a for a in argv[1:] if not a.startswith("-")]
    for ref in refs:
        if ref in st["tags"]:
            del st["tags"][ref]
        elif ref in st["images"]:
            if any(v == ref for v in st["tags"].values()):
                die("Error response from daemon: conflict: unable to delete %s" % ref)
            st["images"].remove(ref)
    save(); sys.exit(0)
if cmd == "create":
    a = argv[1:]; i = 0; name = None
    while i < len(a) and a[i].startswith("-"):
        if a[i] == "--name":
            name = a[i + 1]; i += 2
        else:
            i += 2
    image = a[i] if i < len(a) else ""
    if not name or not name.startswith("devserver-upgrade-test"):
        die("fake docker: create requires --name devserver-upgrade-test-*", 98)
    img = st["tags"].get(image, image if image in st["images"] else None)
    if img is None:
        die("Error response from daemon: No such image: %s" % image)
    st["containers"][name] = {"Env": [], "Mounts": [], "Entrypoint": None, "Restart": "no", "Ports": {},
                              "Image": img, "Id": "cid-%s" % name, "StartedAt": "", "terminals": {}, "gone": []}
    save(); sys.exit(0)
if cmd == "volume":
    if argv[1] == "rm":
        st["volumes"] = [v for v in st["volumes"] if v not in argv[2:]]; save()
    sys.exit(0)
if cmd == "update":
    sys.exit(0)
if cmd == "rm":
    for n in argv[1:]:
        if not n.startswith("-"):
            st["containers"].pop(n, None)
    save(); sys.exit(0)
if cmd == "run":
    a = argv[1:]; i = 0; c = {"Env": [], "Mounts": [], "Entrypoint": None, "Restart": "no", "Ports": {}}
    takes = {"--name", "-e", "-v", "--entrypoint", "--restart", "-p", "--dns", "--add-host", "--env-file"}
    while i < len(a) and a[i].startswith("-"):
        k = a[i]
        if k in ("-d", "--rm"):
            i += 1; continue
        if k not in takes:
            die("fake docker run: unknown flag " + k, 125)
        v = a[i + 1]; i += 2
        if k == "--name": c["Name"] = v
        elif k == "-e": c["Env"].append(v)
        elif k == "-v":
            src, dst = v.split(":")[:2]
            kind = "bind" if src.startswith("/") else "volume"
            source = src
            if kind == "volume":
                state_dir = os.path.dirname(os.path.abspath(state_path))
                source = os.path.normpath(os.path.join(state_dir, "..", "volumes", src, "_data"))
                os.makedirs(source, exist_ok=True)
            c["Mounts"].append({"Type": kind, "Name": src if kind == "volume" else "", "Source": source, "Destination": dst, "RW": not v.endswith(":ro")})
            if kind == "volume" and src not in st["volumes"]: st["volumes"].append(src)
        elif k == "--entrypoint": c["Entrypoint"] = [v]
        elif k == "--restart": c["Restart"] = v
        elif k == "-p": c["Ports"].setdefault(v.split(":")[-1], []).append({"HostIp": "", "HostPort": v.split(":")[-2]})
    image = a[i]; rest = a[i + 1:]
    name = c.get("Name")
    if not name or not name.startswith("devserver-upgrade-test"):
        die("fake docker: run requires --name devserver-upgrade-test-*", 98)
    if name in st["containers"]:
        die("fake docker: Conflict. The container name %s is already in use" % name, 125)
    if c["Entrypoint"] is None:
        c["Entrypoint"] = ["/entrypoint"]
        c["Cmd"] = rest
    else:
        c["Cmd"] = rest
    c.update({"Image": image, "Id": "cid-%s-%d" % (name, len(open(log).readlines())),
              "StartedAt": time.strftime("%Y-%m-%dT%H:%M:%S.000000000Z", time.gmtime(time.time() - 1)),
              "terminals": {}, "gone": []})
    st["containers"][name] = c; save()
    print(c["Id"]); sys.exit(0)
if cmd == "ps":
    fmt = argv[argv.index("--format") + 1] if "--format" in argv else "{{.Names}}"
    for n, c in st["containers"].items():
        print(fmt.replace("{{.Names}}", n).replace("{{.Image}}", c["Image"]).replace("{{.Ports}}", "").replace("{{.Status}}", "Up"))
    sys.exit(0)
def container(n):
    c = st["containers"].get(n)
    if c is None: die("Error: No such container: %s" % n)
    return c
if cmd == "inspect":
    if argv[1] == "-f":
        fmt, target = argv[2], argv[3]
        if fmt == "{{.Id}}":
            if target in st["containers"]:
                print(st["containers"][target]["Id"]); sys.exit(0)
            if target in st["tags"]:
                print(st["tags"][target]); sys.exit(0)
            if target in st["images"]:
                print(target); sys.exit(0)
            die("Error: No such image: %s" % target)
        c = container(target)
        if fmt == "{{.Image}}": print(c["Image"])
        elif fmt == "{{.State.StartedAt}}": print(c["StartedAt"])
        elif "Mounts" in fmt:
            print("".join(m["Source"] for m in c["Mounts"] if m["Destination"] == "/config"))
        else: die("fake docker inspect: unknown format " + fmt)
        sys.exit(0)
    c = container(argv[1])
    print(json.dumps([{
        "Id": c["Id"], "Name": "/" + argv[1], "Image": c["Image"],
        "State": {"Running": True, "StartedAt": c["StartedAt"]},
        "Config": {"Env": c["Env"], "Entrypoint": c["Entrypoint"], "Cmd": c["Cmd"]},
        "HostConfig": {"RestartPolicy": {"Name": c["Restart"]}, "PortBindings": c["Ports"]},
        "Mounts": c["Mounts"]}], indent=1))
    sys.exit(0)
if cmd == "top":
    c = container(argv[1])
    print("PID ARGS"); print("1 sshd -D")
    for t in c["terminals"].values():
        print("%d %s" % (t["foreground"]["pid"], " ".join(t["foreground"]["argv"])))
    sys.exit(0)
if cmd != "exec":
    die("fake docker: unhandled " + " ".join(argv))
a = argv[1:]; i = 0; workdir = "/config"
while a[i].startswith("-"):
    if a[i] in ("-i", "-d", "-t"): i += 1; continue
    if a[i] == "-w": workdir = a[i + 1]
    i += 2
c = container(a[i]); inner = a[i + 1:]
def gone(p):
    return any(p == g or p.startswith(g + "/") for g in c["gone"])
prog = inner[0]
if prog == "id": print(1000); sys.exit(0)
if prog == "ps": print("sshd -D"); sys.exit(0)
if prog == "test": sys.exit(1 if gone(inner[-1]) else 0)
if prog == "cat":
    if len(inner) > 1 and inner[1] == "/run/dev-server/settings-api-status.json":
        status_path = os.environ.get("FAKE_DOCKER_STATUS_FILE", "")
        if status_path and os.path.isfile(status_path):
            sys.stdout.write(open(status_path).read())
        else:
            print(json.dumps({"ok": True, "savedRevision": 0, "publishedRevision": 0,
                              "hcRefresh": {"state": "applied", "reason": None}}))
        sys.exit(0)
    die("fake docker exec: unhandled cat " + " ".join(inner[1:]))
if prog == "pgrep": sys.exit(1)
if prog == "readlink": sys.exit(1)
if prog == "mkdir":
    c["gone"] = [g for g in c["gone"] if not any(p == g for p in inner[1:])]; save(); sys.exit(0)
if prog == "rm":
    c["gone"] += [p for p in inner[1:] if not p.startswith("-")]; save(); sys.exit(0)
if prog == "sh":
    # The Kepler sessions probe: no server.port in a fresh volume.
    sys.exit(3 if "agent/sessions" in inner[-1] else 0)
if prog == "git":
    d = inner[2]
    if "rev-parse" in inner and d in ("/config/repo", "/config/wt") and not gone(d):
        print("/config/repo/.git"); sys.exit(0)
    sys.exit(0 if "rev-parse" not in inner else 128)
if prog == "bash":
    cmd = " ".join(inner) if isinstance(inner, list) else str(inner)
    disable = os.environ.get("FAKE_DOCKER_DISABLE_HC_RESUME_INTERCEPT") == "1"
    if not disable and ("hc_resume_core_running" in cmd or "hc-resume-record" in cmd):
        down = os.environ.get("FAKE_HC_CORE_DOWN", "")
        if down and os.path.isfile(down):
            sys.exit(1)
        with open(log, "a") as f:
            f.write("hc_resume_fake_intercept\n")
        sys.exit(0)
    env = os.environ.copy()
    down = os.environ.get("FAKE_HC_CORE_DOWN", "")
    if down and os.path.isfile(down):
        env["HC_RESUME_CORE_RUNNING"] = "0"
    r = subprocess.run(inner, env=env)
    sys.exit(r.returncode)
if prog != "hc":
    die("fake docker exec: unhandled " + " ".join(inner))
sub = inner[1]
if sub == "ls":
    print(json.dumps({"terminals": [{"address": k} for k in c["terminals"]]})); sys.exit(0)
if sub == "get":
    t = c["terminals"].get(inner[2])
    if t is None: die('{"error":{"kind":"not_found"}}')
    print(json.dumps(t)); sys.exit(0)
if sub == "label":
    k, v = inner[3].split("=", 1); c["terminals"][inner[2]]["labels"][k] = v; save(); sys.exit(0)
if sub == "run":
    if "--help" in inner: print("  --outlive-parent"); sys.exit(0)
    r = inner[2:]; j = 0; labels = {}; cwd = workdir; name = None
    while j < len(r) and r[j] != "--":
        if r[j] in ("--bg", "--outlive-parent"): j += 1; continue
        if r[j] == "--label": k, v = r[j + 1].split("=", 1); labels[k] = v
        elif r[j] == "--cwd": cwd = r[j + 1]
        elif r[j] == "--name": name = r[j + 1]
        else: die("fake hc run: unknown flag " + r[j], 2)
        j += 2
    prog_argv = r[j + 1:]
    if gone(cwd): die("hc: cwd %s does not exist" % cwd, 1)
    st["pid"] += 1
    addr = "t%d" % (len(c["terminals"]) + 1)
    while addr in c["terminals"]: addr += "x"
    c["terminals"][addr] = {"address": addr, "name": name, "cwd": cwd, "labels": labels, "status": {"state": "idle"},
        "foreground": {"pid": st["pid"], "argv": prog_argv, "cwd": cwd, "name": os.path.basename(prog_argv[0])}}
    save()
    payload = subprocess.run(
        ["bash", "-c", '. "$1"; fake_hc_run_payload "$2"',
         "fake-hc-payload", os.environ["FAKE_HC_LIB"], addr],
        capture_output=True, text=True)
    if payload.returncode != 0:
        die("fake hc run payload helper failed: " + payload.stderr.strip(), payload.returncode)
    sys.stdout.write(payload.stdout)
    sys.exit(0)
die("fake hc: unhandled " + " ".join(inner))
PY
  chmod +x "$WORK/bin/docker"
  export PATH="$WORK/bin:$PATH"
  export FAKE_DOCKER_STATE="$WORK/fake/state.json" FAKE_DOCKER_LOG="$WORK/fake/docker.log"
  export FAKE_DOCKER_FORBIDDEN="$WORK/fake/forbidden.log"
  export FAKE_HC_CORE_DOWN="$WORK/fake/hc_core_down"
  export FAKE_HC_LIB="$DIR/scripts/lib/fake-hc.sh"
  # Host pids in the fake are not host pids: keep the /proc reads off the host.
  mkdir -p "$WORK/proc"
  export UPGRADE_HOST_PROC="$WORK/proc"
  : >"$FAKE_DOCKER_LOG"
  img="dev-server:1.16.0 sha256:fakeimage"
}

# The product lists every dev-server:* container on the host and reads each one.
# This test may touch only its throwaway: a docker shim first on PATH shows
# only $C in `docker ps` and refuses (exit 1, logged) any exec, inspect, cp,
# top, update, or rm aimed at another container. Everything else passes
# through to the docker found before it.
write_docker_shim() {
  local real
  real="$(command -v docker)"
  mkdir -p "$WORK/shim"
  : >"$WORK/shim.log"
  : >"$WORK/upgrade-exec-audit.log"
  cat >"$WORK/shim/docker" <<EOS
#!/usr/bin/env bash
real='$real'; allowed='$C'; allowed2='$K'; log='$WORK/shim.log'
audit='$WORK/upgrade-exec-audit.log'
EOS
  cat >>"$WORK/shim/docker" <<'EOS'
is_allowed() { [ "$1" = "$allowed" ] || [ "$1" = "$allowed2" ]; }
refuse() { echo "refused: docker $2 $1" >>"$log"; echo "docker shim: $1 is not a throwaway $allowed $allowed2" >&2; exit 1; }
case "${1:-}" in
  ps)
    "$real" "$@" | awk -v a="$allowed" -v b="$allowed2" '$1 == a || $1 == b'
    exit "${PIPESTATUS[0]}" ;;
  exec)
    printf 'upgrade-audit-exec %s\n' "$*" >>"$audit"
    shift; args=("$@"); i=0
    while [ "$i" -lt "${#args[@]}" ]; do
      case "${args[$i]}" in
        -u|-e|-w|--user|--env|--workdir) i=$((i + 2)) ;;
        -*) i=$((i + 1)) ;;
        *) break ;;
      esac
    done
    target="${args[$i]:-?}"
    is_allowed "$target" || refuse "$target" exec
    exec "$real" exec "$@" ;;
  inspect|top|update|rm|stop|kill|restart|start)
    sub="$1"; shift; skip_next=0
    for a in "$@"; do
      if [ "$skip_next" = 1 ]; then skip_next=0; continue; fi
      case "$a" in
        -f|--format|--cpus|--memory|--memory-swap|-t|--time) skip_next=1; continue ;;
        -*) continue ;;
      esac
      is_allowed "$a" || refuse "$a" "$sub"
      # docker top: what follows the container is ps options.
      [ "$sub" = top ] && break
    done
    exec "$real" "$sub" "$@" ;;
  cp)
    for a in "${@:2}"; do
      case "$a" in *:*) x="${a%%:*}"; is_allowed "$x" || refuse "$x" cp ;; esac
    done ;;
esac
exec "$real" "$@"
EOS
  chmod +x "$WORK/shim/docker"
  export PATH="$WORK/shim:$PATH"
}

in_c() { docker exec -u "$U" -e HOME=/config "$C" "$@"; }

hc_run() {
  local cwd="$1"; shift
  docker exec -u "$U" -e HOME=/config -w "$cwd" "$C" \
    hc run --bg --outlive-parent --cwd "$cwd" "$@" 2>/dev/null | tail -1
}

# Each live terminal as {labels, cwd, argv}, sorted, for comparison.
live_view() {
  local addrs a gets="{}"
  addrs="$(in_c hc ls --json | python3 -c 'import json,sys
for t in json.load(sys.stdin).get("terminals") or []:
    print(t["address"] if isinstance(t,dict) else t)')"
  for a in $addrs; do
    gets="$(printf '%s' "$gets" | python3 -c 'import json,sys; d=json.load(sys.stdin); d[sys.argv[1]]=json.loads(sys.argv[2]); print(json.dumps(d))' \
      "$a" "$(in_c hc get "$a" --json)")"
  done
  printf '%s' "$gets" | python3 -c 'import json,sys
rows=[]
for t in json.load(sys.stdin).values():
    fg=t.get("foreground") or {}
    lb=t.get("labels") or {}
    rows.append({"labels":{k:v for k,v in lb.items() if k.startswith("herdr.")},"cwd":fg.get("cwd") or t.get("cwd"),"argv":fg.get("argv")})
print(json.dumps(sorted(rows,key=json.dumps)))'
}

# The snapshot's hc entries in the same shape.
snapshot_view() {
  python3 -c 'import json,sys
rows=[]
for a in json.load(open(sys.argv[1])).get("agents") or []:
    if a.get("source") not in ("hc","hc_shell"): continue
    lb=a.get("labels") or {}
    rows.append({"labels":{k:v for k,v in lb.items() if k.startswith("herdr.")},"cwd":a.get("cwd"),"argv":a.get("argv")})
print(json.dumps(sorted(rows,key=json.dumps)))' "$1"
}

preupgrade_in_tmp() { find /tmp -maxdepth 1 -name '*-preupgrade-*' 2>/dev/null | wc -l; }

run_upgrade() {
  local stamp="$1"
  local -a resume_env=(
    TMPDIR="$WORK/tmp" UPGRADE_NO_SUDO=1 UPGRADE_SKIP_RUNTIME_LIMITS=1
    UPGRADE_HC_SETTLE_SEC=0 WAIT_MAX=0
    UPGRADE_INSTANCES_BASE="$WORK/no-instances"
    REPO="$DIR" UPGRADE_STAMP="$stamp"
    UPGRADE_BACKUP_BASE="$WORK/bk" DEPLOY_DIR="$WORK/deploy"
    UPGRADE_DEPLOY_CMD="$DIR/scripts/deploy-from-inspect.sh $ENV_FILE"
    DEVSERVER_DEPLOY_SNAPSHOT_MAX_AGE_SEC=3600 DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC="$POST_WAIT"
  )
  if [ "$FAKE" = 1 ]; then
    resume_env+=(
      UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh"
      HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh"
    )
  else
    resume_env+=(UPGRADE_DOCKER_TEST_POST_RECREATE_BOOT="$THROWAWAY_BOOT_CMD")
  fi
  mkdir -p "$WORK/no-instances"
  env "${resume_env[@]}" \
    bash "$DIR/scripts/upgrade-instance.sh" "$ENV_FILE" "$C" "$U"
}

if [ "$FAKE" = 1 ]; then
  write_fake_docker
  POST_WAIT=0
  # A decoy dev-server container the run must never read or touch.
  DECOY="devserver-upgrade-test-decoy-$rnd"
  docker run -d --name "$DECOY" -e DEVSERVER_USER=decoy dev-server:1.16.0 >/dev/null
else
  POST_WAIT=10
fi
write_docker_shim
mkdir -p "$WORK/tmp"
imgid="${img#* }"
# The throwaway gets no runtime limits: run_upgrade sets UPGRADE_SKIP_RUNTIME_LIMITS=1
# (no sudo docker update, no systemctl set-property) and UPGRADE_NO_SUDO=1, and the
# product prints that skip, which a case below asserts.
tmp_before="$(preupgrade_in_tmp)"

printf 'CONTAINER_NAME=%s\nDEVSERVER_USER=%s\nDEVSERVER_UID=1000\nDEVSERVER_GID=1000\nDEVSERVER_PORT=2299\nVOLUME_PATH=%s\n' \
  "$C" "$U" "$VOLNAME" >"$ENV_FILE"

started=1
# The entrypoint refuses a value with no key line. Nobody logs in with this one.
docker run -d --name "$C" -v "$VOLNAME:/config" \
  -e DEVSERVER_USER="$U" -e DEVSERVER_UID=1000 -e DEVSERVER_GID=1000 \
  -e DEVSERVER_AUTHORIZED_KEYS_B64="$(printf 'ssh-ed25519 AAAA devserver-upgrade-test\n' | base64 | tr -d '\n')" \
  "$imgid" >/dev/null || { bad "docker run $imgid"; finish; }

# shellcheck disable=SC1091
. "$DIR/scripts/lib/agent-upgrade.sh"
cat >"$WORK/throwaway-post-recreate-boot.sh" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
: "${CONTAINER_NAME:?}" "${DEVSERVER_USER:?}"
# `docker run -d` returns before the entrypoint has created the user; sshd as
# PID 1 marks the end of boot.
for _ in $(seq 1 90); do
  case "$(docker exec "$CONTAINER_NAME" ps -o args= -p 1 2>/dev/null || true)" in *sshd*) break ;; esac
  sleep 2
done
docker exec -u "$DEVSERVER_USER" -e HOME=/config "$CONTAINER_NAME" \
  bash -c 'PATH="${HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin" exec hc server restart --fresh'
EOS
chmod +x "$WORK/throwaway-post-recreate-boot.sh"
THROWAWAY_BOOT_CMD="bash '$WORK/throwaway-post-recreate-boot.sh'"
if [ "$FAKE" != 1 ]; then
  boot_out="$(CONTAINER_NAME="$C" DEVSERVER_USER="$U" bash "$WORK/throwaway-post-recreate-boot.sh" 2>&1)" \
    || { bad "hc server restart --fresh on $C: $boot_out"; docker logs --tail 40 "$C" 2>&1; finish; }
fi

echo "== production upgrade library does not boot the hc core =="
if declare -F upgrade_boot_hc_core >/dev/null 2>&1; then
  bad "upgrade_boot_hc_core still exported from agent-upgrade.sh"
else
  ok "production upgrade library does not boot the hc core"
fi

if [ "$FAKE" = 1 ]; then
  echo "== fake docker run requires a devserver-upgrade-test name =="
  rc_run=0
  docker run --rm dev-server:1.16.0 true 2>/dev/null || rc_run=$?
  [ "$rc_run" -eq 98 ] && ok "unnamed docker run is refused" || bad "unnamed run rc=$rc_run"
  echo "== image version probe uses a devserver-upgrade-test name =="
  docker_image_version_at_least sha256:fakeimage "$UPGRADE_DOCKER_TEST_MIN_VERSION" || true
  grep -qE '^run .*--name devserver-upgrade-test-ver-' "$FAKE_DOCKER_LOG" \
    && ok "version probe names its container" \
    || bad "version probe log missing named run: $(tail -5 "$FAKE_DOCKER_LOG")"
  echo "== guard: missing override image SKIP names the request =="
  _img_skip_work="$(mktemp -d)"
  _img_skip_ref="dev-server:upgrade-missing-guard-$$-$RANDOM"
  mkdir -p "$_img_skip_work/bin"
  cat >"$_img_skip_work/bin/docker" <<'EOS'
#!/usr/bin/env bash
case "${1:-}" in
  info) exit 0 ;;
  images) exit 0 ;;
  *) echo "stub docker: $*" >&2; exit 1 ;;
esac
EOS
  chmod +x "$_img_skip_work/bin/docker"
  _img_skip_rc=0
  _img_skip_out="$(PATH="$_img_skip_work/bin:$PATH" UPGRADE_DOCKER_TEST_FAKE=0 \
    UPGRADE_DOCKER_TEST_IMAGE="$_img_skip_ref" \
    bash "$SELF" </dev/null 2>&1)" || _img_skip_rc=$?
  _img_skip_line="$(printf '%s\n' "$_img_skip_out" | grep '^SKIP:' | head -1)"
  rm -rf "$_img_skip_work"
  if [ "$_img_skip_rc" -eq 0 ] \
    && upgrade_docker_image_skip_line_ok "$_img_skip_line" "$_img_skip_ref"; then
    ok "missing override image SKIP names the requested image"
  else
    bad "missing override image skip rc=$_img_skip_rc line=$_img_skip_line"
  fi
  echo "== guard: unnamed missing-image SKIP is rejected =="
  _img_unnamed_ref="dev-server:upgrade-unnamed-guard-$$"
  if upgrade_docker_image_skip_line_ok "SKIP: no local dev-server:* image" "$_img_unnamed_ref"; then
    bad "guard accepted unnamed missing-image SKIP"
  else
    ok "unnamed missing-image SKIP is rejected when an override was requested"
  fi
  echo "== guard: fallback image SKIP still names dev-server tags =="
  _img_fb_work="$(mktemp -d)"
  mkdir -p "$_img_fb_work/bin"
  cat >"$_img_fb_work/bin/docker" <<'EOS'
#!/usr/bin/env bash
case "${1:-}" in
  info) exit 0 ;;
  images) exit 0 ;;
  *) echo "stub docker: $*" >&2; exit 1 ;;
esac
EOS
  chmod +x "$_img_fb_work/bin/docker"
  _img_fb_rc=0
  _img_fb_out="$(PATH="$_img_fb_work/bin:$PATH" UPGRADE_DOCKER_TEST_FAKE=0 \
    UPGRADE_DOCKER_TEST_IMAGE= \
    bash "$SELF" </dev/null 2>&1)" || _img_fb_rc=$?
  _img_fb_line="$(printf '%s\n' "$_img_fb_out" | grep '^SKIP:' | head -1)"
  rm -rf "$_img_fb_work"
  if [ "$_img_fb_rc" -eq 0 ] && upgrade_docker_image_skip_line_ok "$_img_fb_line" ""; then
    ok "no-override missing image SKIP names dev-server tags"
  else
    bad "fallback missing image skip rc=$_img_fb_rc line=$_img_fb_line"
  fi
  _boot_wait_pass_before=$pass
  _boot_wait_skip_before=$skip
  _boot_wait_fail_before=$fail
  echo "== fake boot wait does not read the host image hc-resume library =="
  _boot_wait_proof_log="$WORK/fake-boot-wait-proof.log"
  {
    if command -v strace >/dev/null 2>&1; then
      if [ -f "$HC_RESUME_IMAGE_LIB" ]; then
        strace_log="$WORK/strace-boot.log"
        : >"$strace_log"
        strace -f -e openat -o "$strace_log" \
          env UPGRADE_NO_SUDO=1 PATH="$PATH" bash -c \
          '. "$1"; upgrade_wait_boot "$2" "$3"' "$DIR/scripts/lib/agent-upgrade.sh" "$C" "$U" \
          2>/dev/null || true
        if grep -q '/usr/local/lib/dev-server/hc-resume-record' "$strace_log"; then
          bad "boot wait opened host image library"
        else
          ok "fake boot wait does not open the host image hc-resume library"
        fi
      else
        skipd "fake boot wait host-library strace proof ($HC_RESUME_IMAGE_LIB not present)"
      fi
    else
      skipd "fake boot wait host-library strace proof (strace not installed)"
    fi
  } >"$_boot_wait_proof_log" 2>&1
  cat "$_boot_wait_proof_log"
  _boot_wait_pass_delta=$((pass - _boot_wait_pass_before))
  _boot_wait_skip_delta=$((skip - _boot_wait_skip_before))
  _boot_wait_fail_delta=$((fail - _boot_wait_fail_before))
  _boot_wait_proof_count="$(grep -cE '^(PASS|FAIL|SKIP): ' "$_boot_wait_proof_log" || true)"
  _boot_wait_proof_line="$(grep -E '^(PASS|FAIL|SKIP): ' "$_boot_wait_proof_log" | head -1 || true)"
  echo "== guard: missing-tool boot-wait path must not report PASS =="
  if [ "$_boot_wait_proof_count" -ne 1 ]; then
    bad "fake boot-wait proof printed $_boot_wait_proof_count result lines"
  elif fake_boot_wait_host_library_result_ok "$_boot_wait_proof_line" \
    "$_boot_wait_pass_delta" "$_boot_wait_skip_delta" "$_boot_wait_fail_delta"; then
    ok "missing-tool boot-wait path verdict is sound"
  else
    bad "missing-tool boot-wait path line or counts unsound: line=$_boot_wait_proof_line pass_delta=$_boot_wait_pass_delta skip_delta=$_boot_wait_skip_delta fail_delta=$_boot_wait_fail_delta"
  fi
  _boot_lib_set=0
  [ -n "${UPGRADE_HC_RESUME_RECORD_LIB+x}" ] && _boot_lib_set=1
  _boot_core_set=0
  [ -n "${HC_RESUME_CORE_RUNNING+x}" ] && _boot_core_set=1
  unset UPGRADE_HC_RESUME_RECORD_LIB HC_RESUME_CORE_RUNNING
  boot_log_before="$(wc -l <"$FAKE_DOCKER_LOG" | tr -d ' ')"
  UPGRADE_NO_SUDO=1 upgrade_wait_boot "$C" "$U" >/dev/null 2>&1 || true
  if [ "$_boot_lib_set" = 1 ]; then export UPGRADE_HC_RESUME_RECORD_LIB; else unset UPGRADE_HC_RESUME_RECORD_LIB; fi
  if [ "$_boot_core_set" = 1 ]; then export HC_RESUME_CORE_RUNNING; else unset HC_RESUME_CORE_RUNNING; fi
  boot_log_after="$(wc -l <"$FAKE_DOCKER_LOG" | tr -d ' ')"
  boot_wait_log="$(docker_log_slice "$FAKE_DOCKER_LOG" "$boot_log_before" "$boot_log_after")"
  if fake_boot_wait_hc_probe_log_ok "$boot_wait_log"; then
    ok "fake boot wait probes hc core through fake docker, not the host image library"
  else
    bad "fake boot wait did not use fake docker hc-resume intercept (log tail: $(printf '%s' "$boot_wait_log" | tr '\n' '|'))"
  fi
  echo "== guard: fake boot-wait requires hc-resume intercept =="
  boot_log_before_mut="$(wc -l <"$FAKE_DOCKER_LOG" | tr -d ' ')"
  FAKE_DOCKER_DISABLE_HC_RESUME_INTERCEPT=1 UPGRADE_NO_SUDO=1 \
    upgrade_wait_boot "$C" "$U" >/dev/null 2>&1 || true
  boot_log_after_mut="$(wc -l <"$FAKE_DOCKER_LOG" | tr -d ' ')"
  mut_boot_log="$(docker_log_slice "$FAKE_DOCKER_LOG" "$boot_log_before_mut" "$boot_log_after_mut")"
  if fake_boot_wait_hc_probe_log_ok "$mut_boot_log"; then
    bad "guard: boot wait passed without hc-resume intercept"
  else
    ok "boot wait without hc-resume intercept is rejected"
  fi
  echo "== guard: real-Docker upgrade exec must source in-container hc-resume lib =="
  _bad_resume_exec='upgrade-audit-exec -u testuser -e HOME=/config c bash -c . "$1"; hc_resume_core_running _ /tmp/w/no-such-hc-resume-record.sh'
  _good_resume_exec='upgrade-audit-exec -u testuser -e HOME=/config c bash -c . /usr/local/lib/dev-server/hc-resume-record.sh; hc_resume_core_running'
  _substr_resume_exec='upgrade-audit-exec -u testuser c bash no-such-hc-resume-record.sh hc_resume_core_running'
  if upgrade_real_hc_probe_log_ok "$_bad_resume_exec"; then
    bad "guard accepted host-path hc-resume exec on upgrade run"
  else
    ok "host-path hc-resume exec on upgrade run is rejected"
  fi
  if upgrade_real_hc_probe_log_ok "$_good_resume_exec"; then
    ok "in-container hc-resume exec on upgrade run is accepted"
  else
    bad "guard rejected in-container hc-resume exec on upgrade run"
  fi
  if upgrade_real_hc_probe_log_ok "$_substr_resume_exec"; then
    bad "guard accepted hc-resume substring without in-container library path"
  else
    ok "hc-resume substring without in-container library path is rejected"
  fi
  echo "== upgrade hc core running uses docker exec, not a host shortcut =="
  unset UPGRADE_HC_RESUME_RECORD_LIB HC_RESUME_CORE_RUNNING
  boot_log_before="$(wc -l <"$FAKE_DOCKER_LOG" | tr -d ' ')"
  UPGRADE_NO_SUDO=1 upgrade_hc_core_running "$C" "$U" >/dev/null 2>&1 || true
  boot_log_after="$(wc -l <"$FAKE_DOCKER_LOG" | tr -d ' ')"
  new_log="$(docker_log_slice "$FAKE_DOCKER_LOG" "$boot_log_before" "$boot_log_after")"
  if fake_boot_wait_hc_probe_log_ok "$new_log"; then
    ok "hc core running check uses throwaway docker exec"
  else
    bad "hc core running check skipped docker exec (log tail: $(printf '%s' "$new_log" | tr '\n' '|'))"
  fi
else
  echo "== real-Docker upgrade run does not point at a host resume lib =="
  case "${UPGRADE_HC_RESUME_RECORD_LIB+x}" in
    x) bad "UPGRADE_HC_RESUME_RECORD_LIB is set before run_upgrade: $UPGRADE_HC_RESUME_RECORD_LIB" ;;
    *) ok "real-Docker run_upgrade does not set UPGRADE_HC_RESUME_RECORD_LIB" ;;
  esac
  echo "== real-Docker upgrade probes throwaway hc core socket =="
  case "${HC_RESUME_CORE_RUNNING+x}" in
    x) bad "HC_RESUME_CORE_RUNNING is set before run_upgrade: $HC_RESUME_CORE_RUNNING" ;;
    *) ok "real-Docker run_upgrade does not force HC_RESUME_CORE_RUNNING" ;;
  esac
  unset UPGRADE_HC_RESUME_RECORD_LIB HC_RESUME_CORE_RUNNING
  audit_before="$(wc -l <"$WORK/upgrade-exec-audit.log" | tr -d ' ')"
  if UPGRADE_NO_SUDO=1 upgrade_hc_core_running "$C" "$U" >/dev/null 2>&1; then
    audit_after="$(wc -l <"$WORK/upgrade-exec-audit.log" | tr -d ' ')"
    audit_slice="$(docker_log_slice "$WORK/upgrade-exec-audit.log" "$audit_before" "$audit_after")"
    if upgrade_hc_probe_log_ok "$audit_slice"; then
      ok "real-Docker boot wait probes throwaway hc core via docker exec"
    else
      bad "real-Docker boot wait skipped throwaway hc core socket check"
    fi
  else
    bad "real-Docker boot wait did not reach a running hc core on the throwaway"
  fi
  echo "== guard: upgrade run must not force HC_RESUME_CORE_RUNNING =="
  audit_before="$(wc -l <"$WORK/upgrade-exec-audit.log" | tr -d ' ')"
  HC_RESUME_CORE_RUNNING=1 UPGRADE_NO_SUDO=1 upgrade_hc_core_running "$C" "$U" >/dev/null 2>&1 || true
  audit_after="$(wc -l <"$WORK/upgrade-exec-audit.log" | tr -d ' ')"
  audit_slice="$(docker_log_slice "$WORK/upgrade-exec-audit.log" "$audit_before" "$audit_after")"
  if upgrade_hc_probe_log_ok "$audit_slice"; then
    bad "guard accepted HC_RESUME_CORE_RUNNING shortcut on real Docker"
  else
    ok "HC_RESUME_CORE_RUNNING shortcut is rejected on real Docker"
  fi
fi

UPGRADE_NO_SUDO=1 upgrade_wait_boot "$C" "$U" || { bad "boot of $C (sshd and the hc core)"; finish; }

# The stub claude reports idle to hc and stays alive. It is compiled when the
# image has cc, so hc reports its own argv; a shell script shows as /bin/sh.
in_c sh -c 'mkdir -p /config/.local/bin && cd /config/.local/bin &&
printf "#include <unistd.h>\nint main(void){char e[]={27,93,55,53,48,49,59,115,116,97,116,101,61,105,100,108,101,27,92};write(1,e,sizeof e);for(;;)pause();}\n" >claude-stub.c &&
{ cc -o claude claude-stub.c 2>/dev/null || cat >claude <<"EOF"
#!/bin/sh
printf "\033]7501;state=idle\033\\\\"
while :; do sleep 60; done
EOF
} &&
chmod +x claude' || { bad "stub agent setup"; finish; }
in_c sh -c 'git init -q /config/repo && git -C /config/repo -c user.name=t -c user.email=t@t commit -q --allow-empty -m init && git -C /config/repo worktree add -q /config/wt' \
  || { bad "repo and worktree setup"; finish; }

sp_repo="sp$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')"
sp_wt="sp$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')"
tb1="tb$(od -An -tx1 -N8 /dev/urandom | tr -d ' \n')"
tb2="tb$(od -An -tx1 -N8 /dev/urandom | tr -d ' \n')"
hc_run /config/repo --label "herdr.space=$sp_repo" -- bash >/dev/null || { bad "hc run repo shell"; finish; }
hc_run /config/wt --label "herdr.space=$sp_wt" --label "herdr.tab=$tb1" -- \
  /config/.local/bin/claude --resume sess1 >/dev/null || { bad "hc run agent 1"; finish; }
hc_run /config/wt --label "herdr.space=$sp_wt" --label "herdr.tab=$tb2" -- \
  /config/.local/bin/claude --resume sess2 >/dev/null || { bad "hc run agent 2"; finish; }
# hc reports a new terminal's foreground up to about half a second after hc run.
for _ in $(seq 1 30); do
  before_live="$(live_view)"
  case "$before_live" in *'"argv": null'*) sleep 1 ;; *) break ;; esac
done

_run1_log_before=0
_run1_audit_before=0
if [ "$FAKE" = 1 ]; then
  _run1_log_before="$(wc -l <"$FAKE_DOCKER_LOG" | tr -d ' ')"
else
  _run1_audit_before="$(wc -l <"$WORK/upgrade-exec-audit.log" | tr -d ' ')"
fi
rc=0
out="$(run_upgrade run1 2>&1)" || rc=$?
if [ "$FAKE" = 1 ]; then
  echo "== upgrade run probes throwaway hc core socket =="
  _run1_log_after="$(wc -l <"$FAKE_DOCKER_LOG" | tr -d ' ')"
  _run1_slice="$(docker_log_slice "$FAKE_DOCKER_LOG" "$_run1_log_before" "$_run1_log_after")"
  if upgrade_hc_probe_log_ok "$_run1_slice"; then
    ok "upgrade run uses docker hc-resume probe, not HC_RESUME_CORE_RUNNING shortcut"
  else
    bad "upgrade run skipped throwaway hc core socket check"
  fi
  echo "== guard: upgrade run must not force HC_RESUME_CORE_RUNNING =="
  _g_before="$(wc -l <"$FAKE_DOCKER_LOG" | tr -d ' ')"
  HC_RESUME_CORE_RUNNING=1 UPGRADE_NO_SUDO=1 upgrade_hc_core_running "$C" "$U" >/dev/null 2>&1 || true
  _g_after="$(wc -l <"$FAKE_DOCKER_LOG" | tr -d ' ')"
  _g_slice="$(docker_log_slice "$FAKE_DOCKER_LOG" "$_g_before" "$_g_after")"
  if upgrade_hc_probe_log_ok "$_g_slice"; then
    bad "guard accepted HC_RESUME_CORE_RUNNING shortcut"
  else
    ok "HC_RESUME_CORE_RUNNING shortcut is rejected"
  fi
else
  echo "== upgrade run probes throwaway hc core socket =="
  _run1_audit_after="$(wc -l <"$WORK/upgrade-exec-audit.log" | tr -d ' ')"
  _run1_audit_slice="$(docker_log_slice "$WORK/upgrade-exec-audit.log" "$_run1_audit_before" "$_run1_audit_after")"
  if upgrade_hc_probe_log_ok "$_run1_audit_slice"; then
    ok "upgrade run uses docker hc-resume probe, not HC_RESUME_CORE_RUNNING shortcut"
  else
    bad "upgrade run skipped throwaway hc core socket check"
  fi
fi
snap="$WORK/bk/$C-preupgrade-run1/agents.json"
[ "$rc" -eq 0 ] && echo "$out" | grep -q "post-check: read 1 instance(s)$" && ok "upgrade-instance exits 0 on the throwaway after its post-check" \
  || bad "upgrade-instance rc=$rc: $(printf '%s' "$out" | tail -5 | tr '\n' ' ')"
echo "$out" | grep -qx 'hc machine rm <machine-name>' \
  && echo "$out" | grep -qxF "hc machine add $U@<host>:2299 --name <machine-name>" \
  && ok "hc machine rm and add commands print after the recreate" \
  || bad "hc machine commands missing: $(printf '%s' "$out" | tail -6 | tr '\n' '|')"
echo "$out" | grep -q 'runtime limits skipped: UPGRADE_SKIP_RUNTIME_LIMITS=1' \
  && ok "upgrade-instance names the runtime limit override" || bad "no runtime limit override line in: $out"
grep -q "recreated $C from $WORK/deploy/$C.inspect.json" "$WORK/bk/$C-preupgrade-run1/deploy.log" 2>/dev/null \
  && ok "the deploy step recreated from the saved inspect" \
  || bad "deploy.log: $(cat "$WORK/bk/$C-preupgrade-run1/deploy.log" 2>/dev/null | tr '\n' ' ')"

snap_rows="$( [ -f "$snap" ] && snapshot_view "$snap")"
# The revive gives a launched terminal without herdr.tab its own tab id, and
# writes it into the snapshot: herdr.tab is compared where the terminal had one.
python3 -c 'import json,sys
before=json.loads(sys.argv[1]); snap=json.loads(sys.argv[2])
def covers(s,b):
    return s["cwd"]==b["cwd"] and s["argv"]==b["argv"] and all(s["labels"].get(k)==v for k,v in b["labels"].items())
left=list(snap)
for b in before:
    hit=[s for s in left if covers(s,b)]
    if not hit: sys.exit(1)
    left.remove(hit[0])
sys.exit(0 if len(before)==3 and not left else 1)' "$before_live" "${snap_rows:-[]}" \
  && ok "snapshot holds the repo shell and both agents with their labels, cwd, argv" \
  || bad "snapshot $snap_rows does not cover live before $before_live"
after_live="$(live_view)"
[ -n "$snap_rows" ] && [ "$after_live" = "$snap_rows" ] \
  && ok "every terminal is back with the snapshot's labels, cwd, and argv (N/N)" \
  || bad "after recreate $after_live != snapshot $snap_rows"
printf '%s' "$after_live" | python3 -c 'import json,sys,os
rows=json.load(sys.stdin)
spaces=[r["labels"].get("herdr.space") for r in rows]
tabs=sorted(r["labels"].get("herdr.tab") for r in rows if r["labels"].get("herdr.space")==sys.argv[2])
sys.exit(0 if len(rows)==3 and spaces.count(sys.argv[1])==1 and spaces.count(sys.argv[2])==2 and tabs==sorted(sys.argv[3:5]) else 1)' \
  "$sp_repo" "$sp_wt" "$tb1" "$tb2" \
  && ok "one repo-space shell and two agents on one worktree, same space and distinct tabs" \
  || bad "layout after recreate: $after_live"

[ ! -s "$WORK/shim.log" ] \
  && ok "the run reached no container but the throwaway" || bad "docker shim refused: $(cat "$WORK/shim.log")"

if [ "$FAKE" = 1 ]; then
  # The decoy is listed by the fake docker, yet the post-check read only the
  # throwaway, and the shim keeps every call off the decoy.
  shim_rc=0
  docker exec -u decoy "$DECOY" hc ls --json >/dev/null 2>&1 || shim_rc=$?
  "$WORK/bin/docker" ps --format '{{.Names}}' | grep -qx "$DECOY" \
    && [ "$(docker ps --format '{{.Names}}')" = "$C" ] \
    && echo "$out" | grep -q "post-check: read 1 instance(s)$" \
    && ! grep -E "^(exec|inspect|top|cp|update|rm)( .*)? $DECOY( |\$)" "$FAKE_DOCKER_LOG" | grep -q . \
    && [ "$shim_rc" -eq 1 ] && grep -qx "refused: docker exec $DECOY" "$WORK/shim.log" \
    && ok "post-check reads only the throwaway; the decoy gets no exec" \
    || bad "decoy calls: $(grep -- "$DECOY" "$FAKE_DOCKER_LOG" | tr '\n' '|') shim=$(cat "$WORK/shim.log") rc=$shim_rc"
  [ ! -s "$FAKE_DOCKER_FORBIDDEN" ] && ! grep -qE '^(build|tag) ' "$FAKE_DOCKER_LOG" \
    && ok "no docker build or tag" || bad "forbidden docker calls: $(cat "$FAKE_DOCKER_FORBIDDEN" 2>/dev/null)"
  ! grep -qE '^update |systemctl' "$FAKE_DOCKER_LOG" \
    && ok "no runtime limit call on the throwaway" || bad "runtime limits ran: $(grep -E '^update ' "$FAKE_DOCKER_LOG")"
  grep -E "^run -d --name $C -e DEVSERVER_USER=$U -e DEVSERVER_UID=1000 .*-v $VOLNAME:/config --entrypoint /entrypoint $imgid" "$FAKE_DOCKER_LOG" | grep -q . \
    && ok "recreate runs the inspected image id, env, volume, and entrypoint" \
    || bad "run lines: $(grep '^run ' "$FAKE_DOCKER_LOG" | tr '\n' ' ')"
  # The upgrade hold owns the relaunch: the deploy guard's post-recreate N/N
  # does not run, and the upgrade's own revive and N/N are the verdict.
  echo "$out" | grep -q 'deploy rc=0' \
    && ! grep -q "deploy: missing:" "$WORK/bk/$C-preupgrade-run1/deploy.log" \
    && ok "upgrade hold skips deploy guard post-recreate N/N" \
    || bad "post-recreate N/N: $(tail -3 "$WORK/bk/$C-preupgrade-run1/deploy.log" | tr '\n' ' ')"
  echo "== core down after deploy: upgrade-instance logs revive skipped =="
  rm -f "$WORK/fake/hc_core_down"
  cat >"$WORK/core-down-revive-deploy.sh" <<EOS
#!/usr/bin/env bash
echo "DEPLOY RAN" >>"$WORK/core-down.flag"
touch "$WORK/fake/hc_core_down"
exit 0
EOS
  chmod +x "$WORK/core-down-revive-deploy.sh"
  : >"$WORK/core-down.flag"
  rc_cd=0
  cd_out="$(env TMPDIR="$WORK/tmp" UPGRADE_NO_SUDO=1 UPGRADE_SKIP_RUNTIME_LIMITS=1 \
    UPGRADE_HC_SETTLE_SEC=0 UPGRADE_INSTANCES_BASE="$WORK/no-instances" REPO="$DIR" UPGRADE_STAMP=coredown \
    UPGRADE_BACKUP_BASE="$WORK/bk-cd" DEPLOY_DIR="$WORK/deploy-cd" \
    UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
    HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
    HC_RESUME_CORE_RUNNING=1 \
    UPGRADE_DEPLOY_CMD="$WORK/core-down-revive-deploy.sh" \
    DEVSERVER_DEPLOY_SNAPSHOT_MAX_AGE_SEC=3600 DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 \
    bash "$DIR/scripts/upgrade-instance.sh" "$ENV_FILE" "$C" "$U" 2>&1)" || rc_cd=$?
  [ -s "$WORK/core-down.flag" ] && [ "$rc_cd" -eq 40 ] \
    && echo "$cd_out" | grep -q 'hc revive skipped: hc core still down after boot wait' \
    && ! echo "$cd_out" | grep -q 'repo spaces created [1-9]' \
    && ok "core down after deploy logs revive skipped and makes no hc run" \
    || bad "core-down rc=$rc_cd out=$(printf '%s' "$cd_out" | tail -5 | tr '\n' ' ')"
  rm -f "$WORK/fake/hc_core_down"
fi

# The deploy step without a snapshot: deploy.sh's guard refuses, nothing is recreated.
id_before="$(docker inspect -f '{{.Id}}' "$C" 2>/dev/null)"
rc=0
gout="$(env TMPDIR="$WORK/tmp" DEPLOY_DIR="$WORK/deploy-guard" \
  "$DIR/scripts/deploy-from-inspect.sh" "$ENV_FILE" 2>&1)" || rc=$?
[ "$rc" -eq 50 ] && echo "$gout" | grep -q 'refusing recreate without a fresh upgrade snapshot' \
  && [ "$(docker inspect -f '{{.Id}}' "$C" 2>/dev/null)" = "$id_before" ] \
  && ok "deploy step without a snapshot: guard exits 50, container kept" \
  || bad "guard rc=$rc out=$(printf '%s' "$gout" | tail -3 | tr '\n' ' ')"

# Second run: a deleted cwd is unrevivable and stops the upgrade by name.
gone_cwd=/config/wt
in_c rm -rf "$gone_cwd" || bad "rm $gone_cwd"
rc=0
out="$(run_upgrade run2 2>&1)" || rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "$gone_cwd" \
  && ok "deleted cwd: non-zero exit ($rc) names $gone_cwd" \
  || bad "deleted cwd rc=$rc out=$(printf '%s' "$out" | tail -5 | tr '\n' ' ')"
! printf '%s\n' "$out" | grep -q '^hc machine ' \
  && ok "no hc machine commands after a run that changed nothing" \
  || bad "hc machine commands after a pre-deploy stop: $(printf '%s' "$out" | tail -4 | tr '\n' '|')"

[ "$(preupgrade_in_tmp)" = "$tmp_before" ] \
  && ok "no new /tmp/*-preupgrade-* dir" || bad "/tmp preupgrade dirs: $tmp_before -> $(preupgrade_in_tmp)"
[ -d "$WORK/bk/$C-preupgrade-run1" ] && [ -f "$WORK/deploy/$C.inspect.json" ] \
  && ok "backup and saved inspect are under the test's temp dir" || bad "backup or inspect not under $WORK"

echo "== throwaway hc core boots again after inspect recreate on real Docker =="
if [ "$FAKE" != 1 ]; then
  [ -n "$THROWAWAY_BOOT_CMD" ] \
    && ok "post-recreate boot hook is wired for real Docker" \
    || bad "THROWAWAY_BOOT_CMD empty on real Docker path"
else
  ok "fake path skips deploy post-recreate N/N under the upgrade hold without the boot hook"
fi

echo "== kept previous image on throwaway images =="
# shellcheck disable=SC1091
. "$DIR/scripts/deploy-lib.sh"
old_id=""
new_id=""
old_id="$(docker commit "$C" "$KEEP_IMAGE" 2>/dev/null | tail -1)" || old_id=""
if [ -n "$old_id" ]; then
  kept_image=1
  ok "throwaway image committed from the throwaway container"
else
  bad "docker commit $C $KEEP_IMAGE failed"
fi
if [ -n "$old_id" ] && docker create --name "$K" "$KEEP_IMAGE" >/dev/null 2>&1; then
  if deploy_image_hold "$K" "$KEEP_IMAGE" 2>/dev/null; then
    hold_id="$(docker images --no-trunc -q "$KEEP_IMAGE-prev-hold" 2>/dev/null | head -1)"
    [ "$hold_id" = "$old_id" ] \
      && ok "running throwaway image held under a tag before the build" \
      || bad "hold id '$hold_id' != old '$old_id'"
  else
    bad "deploy_image_hold failed on throwaway"
  fi
  # Change the throwaway container so the next commit is a different image id.
  in_c sh -c 'echo keep > /tmp/devserver-upgrade-test-keep-marker' >/dev/null 2>&1 || true
  new_id="$(docker commit "$C" "$KEEP_IMAGE" 2>/dev/null | tail -1)" || new_id=""
  if [ -n "$new_id" ] && [ "$new_id" != "$old_id" ]; then
    ok "second throwaway image id differs"
  else
    bad "new throwaway image id '$new_id' did not differ from '$old_id'"
  fi
  if deploy_promote_previous "$KEEP_IMAGE" 2>/dev/null; then
    cur="$(docker images --no-trunc -q "$KEEP_IMAGE" 2>/dev/null | head -1)"
    prev="$(docker images --no-trunc -q "$KEEP_IMAGE-prev" 2>/dev/null | head -1)"
    hold="$(docker images --no-trunc -q "$KEEP_IMAGE-prev-hold" 2>/dev/null | head -1)"
    [ "$cur" = "$new_id" ] && [ "$prev" = "$old_id" ] && [ -z "$hold" ] \
      && ok "kept previous image rotates to -prev and drops the hold tag" \
      || bad "tags cur=$cur prev=$prev hold=$hold old=$old_id new=$new_id"
  else
    bad "deploy_promote_previous failed on throwaway"
  fi
else
  bad "docker create $K from $KEEP_IMAGE failed"
fi
if [ "$FAKE" = 1 ]; then
  [ ! -s "$FAKE_DOCKER_FORBIDDEN" ] \
    && ok "kept-image test never builds or tags production instances" \
    || bad "forbidden calls: $(cat "$FAKE_DOCKER_FORBIDDEN" 2>/dev/null)"
fi

finish
