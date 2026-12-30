#!/usr/bin/env bash
# test-deploy-image.sh - previous image kept as <image>-prev.
# Behaviour tests drive scripts/deploy.sh and scripts/deploy-lib.sh against a
# stateful fake docker; no real daemon or image is touched.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
FIX="$(mktemp -d /tmp/test-deploy-image.XXXXXX)"
export FIX
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

for tool in python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    skipd "$tool not available"
    echo "PASS=$pass FAIL=$fail SKIP=$skip"
    exit 0
  fi
done

mkdir -p "$FIX/bin" "$FIX/tmp" "$FIX/hc-get"
cat >"$FIX/bin/docker" <<'PY'
#!/usr/bin/env python3
import json, os, sys, time

fix = os.environ["FIX"]
state_path = os.path.join(fix, "state.json")
log_path = os.path.join(fix, "docker.log")
argv = sys.argv[1:]
with open(log_path, "a") as f:
    f.write(" ".join(argv) + "\n")

try:
    st = json.load(open(state_path))
except FileNotFoundError:
    st = {"tags": {}, "containers": {}, "builds": 0, "images": [], "removed": []}

def save():
    json.dump(st, open(state_path, "w"), sort_keys=True)

def die(msg, rc=1):
    sys.stderr.write(msg + "\n")
    sys.exit(rc)

def resolve(src):
    if src in st["tags"]:
        return st["tags"][src]
    if src in st["images"] or src.startswith("sha256:"):
        return src
    return None

def has_ref(ref):
    return ref in st["tags"]

cmd = argv[0] if argv else ""
if cmd == "info":
    print("/fake/docker")
    sys.exit(0)
if cmd == "system":
    print("FakeReclaimable 1GB")
    sys.exit(0)
if cmd == "ps":
    fmt = ""
    if "--format" in argv:
        fmt = argv[argv.index("--format") + 1]
    names = list(st["containers"].keys())
    if "{{.Ports}}" in fmt:
        for n in names:
            print("%s\t0.0.0.0:2222->22/tcp\tUp" % n)
    else:
        for n in names:
            print(n)
    sys.exit(0)
if cmd == "image":
    if len(argv) >= 5 and argv[1] == "inspect" and argv[2] == "-f":
        fmt, target = argv[3], argv[4]
        if fmt == "{{.Id}}":
            fail_inspect = os.path.join(fix, "fail-inspect")
            if os.path.exists(fail_inspect):
                want = open(fail_inspect).read().strip()
                if want in ("all", target):
                    die("Error response from daemon: simulated inspect failure for %s" % target)
            if target in st["tags"]:
                print(st["tags"][target])
                sys.exit(0)
            if target in st["images"]:
                print(target)
                sys.exit(0)
            die("Error: No such image: %s" % target)
    die("fake docker image: unhandled " + " ".join(argv), 99)
if cmd == "inspect":
    if len(argv) >= 4 and argv[1] == "-f":
        fmt, target = argv[2], argv[3]
        if fmt == "{{.Id}}":
            if target in st["tags"]:
                print(st["tags"][target])
                sys.exit(0)
            if target in st["images"]:
                print(target)
                sys.exit(0)
            die("Error: No such image: %s" % target)
        c = st["containers"].get(target)
        if c is None:
            die("Error: No such container: %s" % target)
        if fmt == "{{.Image}}":
            print(c["image"])
        elif fmt == "{{.State.StartedAt}}":
            print(c.get("started", "2020-01-01T00:00:00.000000000Z"))
        elif "Mounts" in fmt:
            print(os.path.join(fix, "vol"))
        else:
            print("")
        sys.exit(0)
    print("[]")
    sys.exit(0)
if cmd == "top":
    print("PID PPID ARGS")
    print("1 0 sshd -D")
    sys.exit(0)
if cmd == "tag":
    if len(argv) < 3:
        die("usage: docker tag src dst", 2)
    src, dst = argv[1], argv[2]
    fail_file = os.path.join(fix, "fail-tag")
    if os.path.exists(fail_file):
        want = open(fail_file).read().strip()
        if want in ("all", dst):
            die("simulated docker tag failure for %s" % dst)
    img = resolve(src)
    if img is None:
        die("Error response from daemon: No such image: %s" % src)
    wrong_file = os.path.join(fix, "wrong-tag")
    if os.path.exists(wrong_file) and open(wrong_file).read().strip() == dst:
        img = "sha256:wrong"
    missing_file = os.path.join(fix, "missing-tag")
    if os.path.exists(missing_file) and open(missing_file).read().strip() == dst:
        sys.exit(0)
    st["tags"][dst] = img
    if img not in st["images"]:
        st["images"].append(img)
    save()
    sys.exit(0)
if cmd == "images":
    if len(argv) >= 3 and argv[1] == "-q":
        ref = argv[2]
        if ref in st["tags"] and st["tags"][ref]:
            print(st["tags"][ref])
        sys.exit(0)
    if "--format" in argv:
        fmt = argv[argv.index("--format") + 1]
        if "{{.ID}}" in fmt:
            def shown(iid):
                if "--no-trunc" in argv:
                    return iid
                return iid.split(":", 1)[-1][:12]
            for ref, iid in sorted(st["tags"].items()):
                print("%s %s" % (ref, shown(iid)))
            for iid in sorted(st["images"]):
                if iid not in st["tags"].values():
                    print("<none>:<none> %s" % shown(iid))
        sys.exit(0)
    sys.exit(0)
if cmd == "rmi":
    if len(argv) < 2:
        die("usage: docker rmi ref", 2)
    ref = argv[1]
    fail_rmi = os.path.join(fix, "fail-rmi")
    if os.path.exists(fail_rmi):
        want = open(fail_rmi).read().strip()
        if want in ("all", ref):
            die("simulated docker rmi failure for %s" % ref)
    if ref in st["tags"]:
        iid = st["tags"].pop(ref)
        if not any(v == iid for v in st["tags"].values()) and iid in st["images"]:
            st["images"].remove(iid)
            st["removed"].append(iid)
        save()
        sys.exit(0)
    refs = [t for t, v in st["tags"].items() if v == ref]
    if len(refs) > 1:
        die("Error response from daemon: conflict: unable to delete %s (must be forced)" % ref)
    if len(refs) == 1:
        # Docker untags the sole remaining tag when an image is removed by id.
        del st["tags"][refs[0]]
        if ref in st["images"]:
            st["images"].remove(ref)
        st["removed"].append(ref)
        save()
        sys.exit(0)
    if ref in st["images"]:
        st["images"].remove(ref)
    st["removed"].append(ref)
    save()
    sys.exit(0)
if cmd == "build":
    if os.path.exists(os.path.join(fix, "build-fail")):
        die("simulated docker build failure")
    if "-t" not in argv:
        die("docker build without -t", 2)
    tag = argv[argv.index("-t") + 1]
    if os.path.exists(os.path.join(fix, "build-same")) and tag in st["tags"]:
        new_id = st["tags"][tag]
    else:
        st["builds"] += 1
        new_id = "sha256:build-%d" % st["builds"]
    st["tags"][tag] = new_id
    if new_id not in st["images"]:
        st["images"].append(new_id)
    save()
    after = os.path.join(fix, "fail-inspect-after-build")
    if os.path.exists(after):
        open(os.path.join(fix, "fail-inspect"), "w").write(open(after).read().strip())
    sys.exit(0)
if cmd == "run":
    if "--rm" in argv:
        for p in argv:
            if p == "/etc/dev-server-toolchain":
                path = os.path.join(fix, "previous-toolchain")
                if os.path.exists(path):
                    sys.stdout.write(open(path).read())
                sys.exit(0)
            if p == "/etc/dev-server-version":
                path = os.path.join(fix, "prev-version")
                if os.path.exists(path):
                    sys.stdout.write(open(path).read())
                sys.exit(0)
        sys.exit(0)
    if os.path.exists(os.path.join(fix, "run-fail")):
        die("simulated docker run failure")
    name = argv[argv.index("--name") + 1] if "--name" in argv else ""
    image = argv[-1]
    img_id = resolve(image) or image
    if img_id not in st["images"]:
        st["images"].append(img_id)
    st["containers"][name] = {
        "image": img_id,
        "started": "2020-01-01T00:00:00.000000000Z",
    }
    save()
    print("cid-%s" % name)
    sys.exit(0)
if cmd == "rm":
    for n in argv[1:]:
        if not n.startswith("-"):
            st["containers"].pop(n, None)
    save()
    sys.exit(0)
if cmd == "exec":
    joined = " ".join(argv)
    if "bash -s" in joined:
        try:
            sys.stdin.read()
        except Exception:
            pass
        sys.exit(0)
    if " hc ls --json" in " " + joined:
        path = os.path.join(fix, "hc-ls.json")
        if os.path.exists(path):
            sys.stdout.write(open(path).read())
        else:
            print('{"terminals":[]}')
        sys.exit(0)
    if " hc get " in " " + joined and "--json" in argv:
        i = argv.index("get")
        addr = argv[i + 1]
        path = os.path.join(fix, "hc-get", addr + ".json")
        if os.path.exists(path):
            sys.stdout.write(open(path).read())
            sys.exit(0)
        die("Error: no such terminal %s" % addr)
    if "agent/sessions" in joined:
        print("[]")
        sys.exit(0)
    if "hc_resume_core_running" in joined:
        sys.exit(0)
    if "ps -o args=" in joined:
        print("/usr/sbin/sshd -D")
        sys.exit(0)
    # busy check's Kepler probe: no server.port file, or pgrep finds no server.
    if " test -f " in " " + joined or " pgrep " in " " + joined:
        sys.exit(1)
    sys.exit(0)
if cmd == "update":
    sys.exit(0)
die("fake docker: unhandled " + " ".join(argv), 99)
PY
cat >"$FIX/bin/df" <<'EOS'
#!/usr/bin/env bash
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/loop2 20971520 15000000 6291456 90% /fake/docker"
EOS
chmod +x "$FIX/bin/docker" "$FIX/bin/df"

FROZEN_EXACTS="NODE_VERSION=24.0.0 GH_VERSION=2.0.0 BUN_VERSION=1.0.0 OPENCODE_VERSION=2.0.0 PLAYWRIGHT_VERSION=1.0.0 AGENT_BROWSER_VERSION=0.1.0 MAESTRO_VERSION=2.0.0 COPILOT_VERSION=1.0.0 CLAUDE_CODE_VERSION=2.0.0 PI_VERSION=1.0.0 SKILLS_CLI_VERSION=1.0.0 VERCEL_VERSION=68.0.0 WRANGLER_VERSION=4.0.0 PNPM_VERSION=11.0.0"
: >"$FIX/previous-toolchain"
for assignment in $FROZEN_EXACTS; do
  printf '%s="%s"\n' "${assignment%%=*}" "${assignment#*=}" >>"$FIX/previous-toolchain"
done
printf '%s\n' "$(cat "$DIR/VERSION")" >"$FIX/prev-version"

cat >"$FIX/env.app" <<'EOS'
CONTAINER_NAME=test-container
DEVSERVER_USER=test
DEVSERVER_UID=1000
DEVSERVER_GID=1000
DEVSERVER_PORT=2222
DEVSERVER_IMAGE=dev-server:app
VOLUME_PATH=/tmp/dev-server-test
EOS

# state_init <container-image-id or -> <current-image-id or ""> [prev-image-id]
state_init() {
  python3 - "$FIX/state.json" "$1" "$2" "${3:-}" <<'PY'
import json, sys
path, container, current, prev = sys.argv[1:5]
tags = {}
images = []
if current:
    tags["dev-server:app"] = current
    images.append(current)
if prev:
    tags["dev-server:app-prev"] = prev
    if prev not in images:
        images.append(prev)
st = {"tags": tags, "containers": {}, "builds": 0, "images": images, "removed": []}
if container != "-":
    st["containers"]["test-container"] = {"image": container, "started": "2020-01-01T00:00:00.000000000Z"}
    if container not in images:
        images.append(container)
json.dump(st, open(path, "w"))
PY
  : >"$FIX/docker.log"
  rm -f "$FIX/build-fail" "$FIX/build-same" "$FIX/fail-tag" "$FIX/wrong-tag" "$FIX/missing-tag" "$FIX/run-fail" "$FIX/hc-ls.json" \
    "$FIX/fail-inspect" "$FIX/fail-inspect-after-build" "$FIX/fail-rmi"
  rm -rf "$FIX/hc-get" "$FIX/vol"
  mkdir -p "$FIX/hc-get" "$FIX/vol"
}

tag_id() {
  python3 - "$FIX/state.json" "$1" <<'PY'
import json, sys
print(json.load(open(sys.argv[1]))["tags"].get(sys.argv[2], ""))
PY
}
container_image() {
  python3 - "$FIX/state.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))["containers"].get("test-container")
print(c["image"] if c else "")
PY
}
tagged_generations() {
  python3 - "$FIX/state.json" <<'PY'
import json, sys
print(len(set(json.load(open(sys.argv[1]))["tags"].values())))
PY
}
max_generations_ok() {
  local n
  n="$(tagged_generations)"
  [ "$n" -le 2 ] || { echo "tagged generations=$n: $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tags"])' "$FIX/state.json")" >&2; return 1; }
}

run_deploy() {
  # shellcheck disable=SC2086
  env -u DEVSERVER_UPGRADE_SECOND_LOOK -u DEVSERVER_DEPLOY_SNAPSHOT \
    -u DEVSERVER_UPGRADE_HOLD_OWNER \
    -u DEVSERVER_KILL_SESSIONS -u DEVSERVER_ACK_UNREVIVABLE \
    -u DEVSERVER_IMAGE -u DEVSERVER_MIN_FREE_GB -u DEVSERVER_PRUNE_ALL \
    -u DEVSERVER_FORCE -u DEVSERVER_UID -u DEVSERVER_DNS -u DEVSERVER_USER \
    -u DEVSERVER_PORT -u DEVSERVER_API_PORT -u DEVSERVER_API_BIND \
    -u DEVSERVER_DASHBOARD_URL -u DEVSERVER_DASHBOARD_TOKEN \
    -u DEVSERVER_DASHBOARD_HOST_IP -u DEV_ENV_SYNC_INTERVAL \
    PATH="$FIX/bin:$PATH" FIX="$FIX" TMPDIR="$FIX/tmp" \
    $FROZEN_EXACTS "$@" \
    "$DIR/scripts/deploy.sh" "$FIX/env.app" --force 2>&1
}

echo "== first install succeeds without a -prev =="
state_init - ""
out="$(run_deploy)"; rc=$?
[ "$rc" -eq 0 ] && [ "$(tag_id dev-server:app)" = "sha256:build-1" ] \
  && [ -z "$(tag_id dev-server:app-prev)" ] && [ -z "$(tag_id dev-server:app-prev-hold)" ] \
  && [ "$(container_image)" = "sha256:build-1" ] \
  && ok "first install succeeds without a -prev" \
  || bad "first install rc=$rc tags=$(cat "$FIX/state.json") out=$(echo "$out" | tail -5)"

echo "== normal upgrade keeps the previous image as -prev =="
state_init sha256:old sha256:old sha256:older
out="$(run_deploy)"; rc=$?
hold_line="$(grep -n '^tag sha256:old dev-server:app-prev-hold$' "$FIX/docker.log" | cut -d: -f1)"
build_line="$(grep -n '^build .* -t dev-server:app ' "$FIX/docker.log" | cut -d: -f1)"
run_line="$(grep -n '^run -d --name test-container' "$FIX/docker.log" | cut -d: -f1)"
[ "$rc" -eq 0 ] && [ -n "$hold_line" ] && [ -n "$build_line" ] && [ -n "$run_line" ] \
  && [ "$hold_line" -lt "$build_line" ] && [ "$build_line" -lt "$run_line" ] \
  && ok "running image is held under a tag before the build" \
  || bad "hold/build order rc=$rc hold=$hold_line build=$build_line run=$run_line out=$(echo "$out" | tail -5)"
prev_line="$(grep -n '^tag sha256:old dev-server:app-prev$' "$FIX/docker.log" | cut -d: -f1 | head -1)"
rm_line="$(grep -n '^rm -f test-container$' "$FIX/docker.log" | cut -d: -f1 | head -1)"
[ -n "$prev_line" ] && [ -n "$rm_line" ] && [ "$prev_line" -lt "$rm_line" ] \
  && ok "-prev is set before the container is removed" \
  || bad "prev/rm order rc=$rc prev=$prev_line rm=$rm_line out=$(echo "$out" | tail -5)"
oldrm_line="$(grep -n '^rmi sha256:older$' "$FIX/docker.log" | cut -d: -f1 | head -1)"
[ -n "$oldrm_line" ] && [ -n "$rm_line" ] && [ "$oldrm_line" -lt "$rm_line" ] \
  && ok "the older generation is removed when -prev is set before the recreate" \
  || bad "old generation/rm order oldrm=$oldrm_line rm=$rm_line log=$(cat "$FIX/docker.log")"
[ "$(tag_id dev-server:app)" = "sha256:build-1" ] && [ "$(tag_id dev-server:app-prev)" = "sha256:old" ] \
  && [ -z "$(tag_id dev-server:app-prev-hold)" ] && [ "$(container_image)" = "sha256:build-1" ] \
  && ok "normal upgrade keeps the previous good image as -prev" \
  || bad "normal upgrade tags=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tags"])' "$FIX/state.json") out=$(echo "$out" | tail -5)"
max_generations_ok && ok "normal upgrade leaves at most two tagged generations" \
  || bad "normal upgrade left more than two tagged generations"
python3 - "$FIX/state.json" <<'PY' && ok "old -prev generation is removed" || bad "old -prev generation still present"
import json, sys
st = json.load(open(sys.argv[1]))
assert "sha256:older" not in st["images"]
assert "sha256:older" not in st["tags"].values()
PY

echo "== failed build never replaces -prev and leaves the container untouched =="
state_init sha256:old sha256:old sha256:older
touch "$FIX/build-fail"
out="$(run_deploy)"; rc=$?
[ "$rc" -ne 0 ] && [ "$(container_image)" = "sha256:old" ] \
  && [ "$(tag_id dev-server:app)" = "sha256:old" ] \
  && [ "$(tag_id dev-server:app-prev)" = "sha256:older" ] \
  && [ "$(tag_id dev-server:app-prev-hold)" = "sha256:old" ] \
  && ! grep -qE '^(rm -f|run -d)' "$FIX/docker.log" \
  && ok "failed build never replaces the last good -prev" \
  || bad "failed build rc=$rc tags=$(cat "$FIX/state.json" 2>/dev/null) out=$(echo "$out" | tail -5)"
rm -f "$FIX/build-fail"
out="$(run_deploy)"; rc=$?
[ "$rc" -eq 0 ] && [ "$(tag_id dev-server:app-prev)" = "sha256:old" ] \
  && [ "$(tag_id dev-server:app)" = "sha256:build-1" ] \
  && [ -z "$(tag_id dev-server:app-prev-hold)" ] && max_generations_ok \
  && ok "good upgrade after a failed build keeps the last good one as -prev" \
  || bad "good after failed build rc=$rc tags=$(cat "$FIX/state.json") out=$(echo "$out" | tail -5)"

echo "== refused recreate leaves the container and -prev intact =="
state_init sha256:old sha256:old sha256:older
printf '%s\n' '{"terminals":[{"address":"t1"}]}' >"$FIX/hc-ls.json"
printf '%s\n' '{"address":"t1","name":"a1","labels":{"herdr.space":"sp1"},"foreground":{"name":"grok","argv":["grok","--resume","s1"],"cwd":"/wt"}}' >"$FIX/hc-get/t1.json"
out="$(run_deploy)"; rc=$?
[ "$rc" -eq 50 ] && [ "$(container_image)" = "sha256:old" ] \
  && [ "$(tag_id dev-server:app)" = "sha256:build-1" ] \
  && [ "$(tag_id dev-server:app-prev)" = "sha256:older" ] \
  && [ "$(tag_id dev-server:app-prev-hold)" = "sha256:old" ] \
  && ! grep -qE '^(rm -f|run -d)' "$FIX/docker.log" \
  && ok "refused recreate leaves the container and -prev intact" \
  || bad "refused recreate rc=$rc tags=$(cat "$FIX/state.json") out=$(echo "$out" | tail -5)"
rm -f "$FIX/hc-ls.json"
rm -rf "$FIX/hc-get"; mkdir -p "$FIX/hc-get"
out="$(run_deploy)"; rc=$?
[ "$rc" -eq 0 ] && [ "$(tag_id dev-server:app)" = "sha256:build-2" ] \
  && [ "$(tag_id dev-server:app-prev)" = "sha256:old" ] \
  && [ -z "$(tag_id dev-server:app-prev-hold)" ] \
  && [ "$(container_image)" = "sha256:build-2" ] && max_generations_ok \
  && ok "good upgrade after a refused recreate keeps the last good one as -prev" \
  || bad "good after refused rc=$rc tags=$(cat "$FIX/state.json") out=$(echo "$out" | tail -5)"

echo "== another run's unexpired hold stops deploy with 10 before the recreate =="
state_init sha256:old sha256:old sha256:older
mkdir -p "$FIX/vol/.dev-server"
printf '%s other-upgrade\n' "$(( $(date +%s) + 600 ))" >"$FIX/vol/.dev-server/hc-upgrade-hold"
cp "$FIX/vol/.dev-server/hc-upgrade-hold" "$FIX/hold-race"
out="$(run_deploy DEVSERVER_UPGRADE_SECOND_LOOK=1 DEVSERVER_UPGRADE_HOLD_OWNER=deploy-owner)"; rc=$?
[ "$rc" -eq 10 ] && echo "$out" | grep -q 'another upgrade holds it' \
  && echo "$out" | grep -q 'busy, nothing changed' \
  && cmp -s "$FIX/vol/.dev-server/hc-upgrade-hold" "$FIX/hold-race" \
  && ! grep -qE '^(rm -f|run -d)' "$FIX/docker.log" \
  && ok "another run's hold stops deploy with 10 and stays byte-for-byte" \
  || bad "deploy hold race rc=$rc same=$(cmp -s "$FIX/vol/.dev-server/hc-upgrade-hold" "$FIX/hold-race" && echo yes || echo no) out=$(echo "$out" | tail -8)"

echo "== busy second look exits 10 and leaves the container and -prev unchanged =="
state_init sha256:old sha256:old sha256:older
snap="$FIX/snap-busy"
mkdir -p "$snap"
printf '%s\n' '{"terminals":[{"address":"t1"}]}' >"$FIX/hc-ls.json"
printf '%s\n' '{"address":"t1","name":"a1","labels":{"herdr.space":"sp1"},"status":{"state":"working"},"foreground":{"name":"grok","argv":["grok","--resume","s1"],"cwd":"/wt"}}' >"$FIX/hc-get/t1.json"
python3 - "$snap/agents.json" <<'PY'
import json, sys
json.dump({
    "container": "test-container",
    "agents": [{
        "address": "t1", "name": "a1", "labels": {"herdr.space": "sp1"},
        "cwd": "/wt", "argv": ["grok", "--resume", "s1"], "mode": "tui", "source": "hc",
    }],
}, open(sys.argv[1], "w"))
PY
printf 'id,adapter,state,label\n' >"$snap/live-sessions.csv"
touch "$snap/agents.json"
out="$(run_deploy DEVSERVER_UPGRADE_SECOND_LOOK=1 DEVSERVER_DEPLOY_SNAPSHOT="$snap")"; rc=$?
[ "$rc" -eq 10 ] && [ "$(container_image)" = "sha256:old" ] \
  && [ "$(tag_id dev-server:app)" = "sha256:build-1" ] \
  && [ "$(tag_id dev-server:app-prev)" = "sha256:older" ] \
  && [ "$(tag_id dev-server:app-prev-hold)" = "sha256:old" ] \
  && ! grep -qE '^(rm -f|run -d)' "$FIX/docker.log" \
  && echo "$out" | grep -q 'busy' \
  && ok "busy second look leaves the container and -prev unchanged" \
  || bad "second look rc=$rc tags=$(cat "$FIX/state.json") out=$(echo "$out" | tail -8)"
rm -f "$FIX/hc-ls.json"
rm -rf "$FIX/hc-get" "$snap"; mkdir -p "$FIX/hc-get"

echo "== tag failure stops before touching the container =="
state_init sha256:old sha256:old sha256:older
printf '%s' 'dev-server:app-prev-hold' >"$FIX/fail-tag"
out="$(run_deploy)"; rc=$?
[ "$rc" -ne 0 ] && [ "$(container_image)" = "sha256:old" ] \
  && [ "$(tag_id dev-server:app)" = "sha256:old" ] \
  && [ "$(tag_id dev-server:app-prev)" = "sha256:older" ] \
  && [ -z "$(tag_id dev-server:app-prev-hold)" ] \
  && ! grep -q '^build ' "$FIX/docker.log" \
  && ! grep -qE '^(rm -f|run -d)' "$FIX/docker.log" \
  && ok "tag failure returns non-zero before the container is touched" \
  || bad "tag failure rc=$rc log=$(tr '\n' '|' <"$FIX/docker.log") out=$(echo "$out" | tail -5)"
echo "$out" | grep -q 'cannot hold the running image' \
  && echo "$out" | grep -q 'simulated docker tag failure' \
  && ok "tag failure states why" \
  || bad "tag failure message: $out"

echo "== wrong -prev before the recreate fails with a reason and no docker rm =="
state_init sha256:old sha256:old sha256:older
printf '%s' 'dev-server:app-prev' >"$FIX/wrong-tag"
out="$(run_deploy)"; rc=$?
[ "$rc" -ne 0 ] && [ "$(tag_id dev-server:app)" = "sha256:build-1" ] \
  && [ "$(container_image)" = "sha256:old" ] \
  && ! grep -qE '^(rm -f|run -d)' "$FIX/docker.log" \
  && echo "$out" | grep -q 'dev-server:app-prev points to' \
  && ok "a wrong -prev stops before the recreate with a reason" \
  || bad "wrong prev rc=$rc tags=$(cat "$FIX/state.json") out=$(echo "$out" | tail -5)"

echo "== missing -prev before the recreate fails with a reason and no docker rm =="
state_init sha256:old sha256:old
printf '%s' 'dev-server:app-prev' >"$FIX/missing-tag"
out="$(run_deploy)"; rc=$?
[ "$rc" -ne 0 ] && [ "$(tag_id dev-server:app)" = "sha256:build-1" ] \
  && [ -z "$(tag_id dev-server:app-prev)" ] \
  && [ "$(container_image)" = "sha256:old" ] \
  && ! grep -qE '^(rm -f|run -d)' "$FIX/docker.log" \
  && echo "$out" | grep -q "dev-server:app-prev points to 'nothing'" \
  && ok "a missing -prev stops before the recreate with a reason" \
  || bad "missing prev rc=$rc tags=$(cat "$FIX/state.json") out=$(echo "$out" | tail -5)"

echo "== -prev tag failure before the recreate stops before docker rm and keeps the old -prev =="
state_init sha256:old sha256:old sha256:older
printf '%s' 'dev-server:app-prev' >"$FIX/fail-tag"
out="$(run_deploy)"; rc=$?
[ "$rc" -ne 0 ] && [ "$(tag_id dev-server:app-prev)" = "sha256:older" ] \
  && [ "$(tag_id dev-server:app)" = "sha256:build-1" ] \
  && [ "$(tag_id dev-server:app-prev-hold)" = "sha256:old" ] \
  && [ "$(container_image)" = "sha256:old" ] \
  && ! grep -qE '^(rm -f|run -d)' "$FIX/docker.log" \
  && echo "$out" | grep -q 'cannot set dev-server:app-prev' \
  && echo "$out" | grep -q 'simulated docker tag failure' \
  && ok "failed -prev tag stops before the container is touched and preserves the old previous image" \
  || bad "failed prev tag rc=$rc tags=$(cat "$FIX/state.json") out=$(echo "$out" | tail -5)"

echo "== hold tag inspect failure before the build stops before building =="
state_init sha256:old sha256:old sha256:older
printf '%s' 'dev-server:app-prev-hold' >"$FIX/fail-inspect"
out="$(run_deploy)"; rc=$?
[ "$rc" -ne 0 ] && [ "$(container_image)" = "sha256:old" ] \
  && [ "$(tag_id dev-server:app)" = "sha256:old" ] \
  && [ "$(tag_id dev-server:app-prev)" = "sha256:older" ] \
  && [ -z "$(tag_id dev-server:app-prev-hold)" ] \
  && ! grep -q '^build ' "$FIX/docker.log" \
  && ! grep -qE '^(rm -f|run -d)' "$FIX/docker.log" \
  && echo "$out" | grep -q 'cannot inspect image dev-server:app-prev-hold' \
  && ok "hold tag inspect failure stops before the build with a reason" \
  || bad "hold inspect before build rc=$rc tags=$(cat "$FIX/state.json") out=$(echo "$out" | tail -5)"

echo "== hold tag inspect failure before the recreate fails with a reason and no docker rm =="
state_init sha256:old sha256:old sha256:older
printf '%s' 'dev-server:app-prev-hold' >"$FIX/fail-inspect-after-build"
out="$(run_deploy)"; rc=$?
[ "$rc" -ne 0 ] && [ "$(container_image)" = "sha256:old" ] \
  && [ "$(tag_id dev-server:app)" = "sha256:build-1" ] \
  && [ "$(tag_id dev-server:app-prev)" = "sha256:older" ] \
  && [ "$(tag_id dev-server:app-prev-hold)" = "sha256:old" ] \
  && ! grep -qE '^(rm -f|run -d)' "$FIX/docker.log" \
  && echo "$out" | grep -q 'cannot inspect image dev-server:app-prev-hold' \
  && echo "$out" | grep -q 'simulated inspect failure' \
  && ok "hold tag inspect failure stops before the recreate with a reason" \
  || bad "hold inspect failure rc=$rc tags=$(cat "$FIX/state.json") out=$(echo "$out" | tail -5)"

echo "== a failed hold drop after the recreate is non-zero with a reason =="
state_init sha256:old sha256:old sha256:older
printf '%s' 'dev-server:app-prev-hold' >"$FIX/fail-rmi"
out="$(run_deploy)"; rc=$?
[ "$rc" -ne 0 ] && [ "$(container_image)" = "sha256:build-1" ] \
  && [ "$(tag_id dev-server:app)" = "sha256:build-1" ] \
  && [ "$(tag_id dev-server:app-prev)" = "sha256:old" ] \
  && [ "$(tag_id dev-server:app-prev-hold)" = "sha256:old" ] \
  && echo "$out" | grep -q 'cannot drop dev-server:app-prev-hold' \
  && echo "$out" | grep -q 'simulated docker rmi failure' \
  && ok "failed hold drop fails non-zero with a reason" \
  || bad "hold drop rc=$rc tags=$(cat "$FIX/state.json") out=$(echo "$out" | tail -5)"

# On the upgrade path deploy.sh exits 0 and leaves the hold for
# upgrade-instance.sh; the tag state is what a later revive or N/N failure keeps.
echo "== failed upgrade after recreate with no prior -prev sets -prev to the running image =="
state_init sha256:old sha256:old
out="$(run_deploy DEVSERVER_UPGRADE_SECOND_LOOK=1 DEVSERVER_UPGRADE_HOLD_OWNER=deploy-owner)"; rc=$?
hold_owner="$(cut -d' ' -f2 "$FIX/vol/.dev-server/hc-upgrade-hold" 2>/dev/null || true)"
[ "$rc" -eq 0 ] && [ "$(tag_id dev-server:app)" = "sha256:build-1" ] \
  && [ "$(tag_id dev-server:app-prev)" = "sha256:old" ] \
  && [ "$(tag_id dev-server:app-prev-hold)" = "sha256:old" ] \
  && [ "$(container_image)" = "sha256:build-1" ] \
  && [ "$hold_owner" = deploy-owner ] \
  && ok "failed upgrade after recreate with no prior -prev leaves the running image as -prev" \
  || bad "failed upgrade no prior prev rc=$rc tags=$(cat "$FIX/state.json") out=$(echo "$out" | tail -5)"

echo "== failed upgrade after recreate with older -prev sets -prev to the running image =="
state_init sha256:old sha256:old sha256:older
out="$(run_deploy DEVSERVER_UPGRADE_SECOND_LOOK=1 DEVSERVER_UPGRADE_HOLD_OWNER=deploy-owner)"; rc=$?
[ "$rc" -eq 0 ] && [ "$(tag_id dev-server:app)" = "sha256:build-1" ] \
  && [ "$(tag_id dev-server:app-prev)" = "sha256:old" ] \
  && [ "$(tag_id dev-server:app-prev-hold)" = "sha256:old" ] \
  && [ "$(container_image)" = "sha256:build-1" ] \
  && ok "failed upgrade after recreate with older -prev uses the image that was running" \
  || bad "failed upgrade older prev rc=$rc tags=$(cat "$FIX/state.json") out=$(echo "$out" | tail -5)"

echo "== two failed attempts then a good one keep the last good image as -prev =="
state_init sha256:old sha256:old
out1="$(run_deploy DEVSERVER_UPGRADE_SECOND_LOOK=1 DEVSERVER_UPGRADE_HOLD_OWNER=deploy-owner)"; rc1=$?
prev1="$(tag_id dev-server:app-prev)"
hold1="$(tag_id dev-server:app-prev-hold)"
out2="$(run_deploy DEVSERVER_UPGRADE_SECOND_LOOK=1 DEVSERVER_UPGRADE_HOLD_OWNER=deploy-owner)"; rc2=$?
prev2="$(tag_id dev-server:app-prev)"
hold2="$(tag_id dev-server:app-prev-hold)"
container2="$(container_image)"
out3="$(run_deploy)"; rc3=$?
[ "$rc1" -eq 0 ] && [ "$rc2" -eq 0 ] && [ "$rc3" -eq 0 ] \
  && [ "$prev1" = "sha256:old" ] && [ "$hold1" = "sha256:old" ] \
  && [ "$prev2" = "sha256:old" ] && [ "$hold2" = "sha256:old" ] \
  && [ "$container2" = "sha256:build-2" ] \
  && [ "$(tag_id dev-server:app)" = "sha256:build-3" ] \
  && [ "$(tag_id dev-server:app-prev)" = "sha256:old" ] \
  && [ -z "$(tag_id dev-server:app-prev-hold)" ] \
  && [ "$(container_image)" = "sha256:build-3" ] && max_generations_ok \
  && ok "two failed attempts and a good one keep the last good image as -prev" \
  || bad "two failed then good rc=$rc1/$rc2/$rc3 prev=$prev1/$prev2 hold=$hold1/$hold2 container2=$container2 tags=$(cat "$FIX/state.json") out=$(echo "$out3" | tail -5)"

echo "== another instance's tag on the older generation survives a good upgrade =="
state_init sha256:old sha256:old sha256:older
python3 - "$FIX/state.json" <<'PY'
import json, sys
p = sys.argv[1]
st = json.load(open(p))
st["tags"]["dev-server:other"] = "sha256:older"
json.dump(st, open(p, "w"))
PY
out="$(run_deploy)"; rc=$?
[ "$rc" -eq 0 ] && [ "$(tag_id dev-server:app)" = "sha256:build-1" ] \
  && [ "$(tag_id dev-server:app-prev)" = "sha256:old" ] \
  && [ -z "$(tag_id dev-server:app-prev-hold)" ] \
  && [ "$(tag_id dev-server:other)" = "sha256:older" ] \
  && ok "the older generation's other-instance tag survives a good upgrade" \
  || bad "other tag rc=$rc tags=$(cat "$FIX/state.json") out=$(echo "$out" | tail -5)"

echo "== unchanged image with no prior -prev sets -prev to the current image =="
state_init sha256:old sha256:old
touch "$FIX/build-same"
out="$(run_deploy)"; rc=$?
[ "$rc" -eq 0 ] && [ "$(tag_id dev-server:app)" = "sha256:old" ] \
  && [ "$(tag_id dev-server:app-prev)" = "sha256:old" ] \
  && [ -z "$(tag_id dev-server:app-prev-hold)" ] \
  && [ "$(container_image)" = "sha256:old" ] \
  && ok "an unchanged image rebuild sets -prev when there was none" \
  || bad "unchanged no-prev rc=$rc tags=$(cat "$FIX/state.json") out=$(echo "$out" | tail -5)"

echo "== unchanged image with an older -prev sets -prev to the current image and removes the older one =="
state_init sha256:old sha256:old sha256:older
touch "$FIX/build-same"
out="$(run_deploy)"; rc=$?
older_gone=1
python3 - "$FIX/state.json" <<'PY' || older_gone=0
import json, sys
st = json.load(open(sys.argv[1]))
assert "sha256:older" not in st["images"]
assert "sha256:older" not in st["tags"].values()
PY
[ "$rc" -eq 0 ] && [ "$(tag_id dev-server:app)" = "sha256:old" ] \
  && [ "$(tag_id dev-server:app-prev)" = "sha256:old" ] \
  && [ -z "$(tag_id dev-server:app-prev-hold)" ] \
  && [ "$(container_image)" = "sha256:old" ] && max_generations_ok \
  && [ "$older_gone" -eq 1 ] \
  && ok "an unchanged image rebuild moves -prev to the current image and removes the older generation" \
  || bad "unchanged older prev rc=$rc tags=$(cat "$FIX/state.json") out=$(echo "$out" | tail -5)"

echo "== deploy_prune_cache prunes builder cache only on request =="
: >"$FIX/docker.log"
env PATH="$FIX/bin:$PATH" FIX="$FIX" bash -c '. "$0"; deploy_prune_cache' "$DIR/scripts/deploy-lib.sh" >/dev/null 2>&1
! grep -q 'builder prune' "$FIX/docker.log" && ok "default leaves builder cache untouched" \
  || bad "default pruned builder cache"
: >"$FIX/docker.log"
env PATH="$FIX/bin:$PATH" FIX="$FIX" DEVSERVER_PRUNE_ALL=1 bash -c '. "$0"; deploy_prune_cache' "$DIR/scripts/deploy-lib.sh" >/dev/null 2>&1
grep -q '^builder prune -a -f$' "$FIX/docker.log" && ok "DEVSERVER_PRUNE_ALL prunes builder cache" \
  || bad "prune-all missing: $(cat "$FIX/docker.log")"

echo
echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
