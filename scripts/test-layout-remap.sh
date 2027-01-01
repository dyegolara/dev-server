#!/usr/bin/env bash
# test-layout-remap.sh - the Herdr app layout document follows the revive.
# Python-level cases through the upgrade_revive.py CLI: layout-map (snapshot
# address -> live address, the N/N matching) and remap-layout (the pure remap).
# Document shapes: herdr-app src/mirror.rs (Document/SharedSpace/SharedTab) and
# src/layout.rs (Node: block/row/column/stack, floating).
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
FIX="$(mktemp -d /tmp/test-layout-remap.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

for tool in jq python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    skipd "$tool not available"
    echo "PASS=$pass FAIL=$fail SKIP=$skip"
    exit 0
  fi
done

REVIVE="$DIR/scripts/lib/upgrade_revive.py"

# remap <doc-json> <map-json>: the remapped document, compact.
remap() { printf '%s' "$1" | python3 "$REVIVE" remap-layout "$2" | jq -cS .; }
# same <a-json> <b-json>: equal as JSON.
same() { [ "$(jq -cS . <<<"$1")" = "$(jq -cS . <<<"$2")" ]; }

# tab <id> <root-children-json>: a tab whose root row has the tab's id.
tab() { jq -nc --arg id "$1" --argjson c "$2" '{id:$id,name:"",root:{id:$id,type:"row",children:$c}}'; }
# pane <id> <terminal> [size-json]
pane() {
  jq -nc --arg id "$1" --arg t "$2" --argjson s "${3:-null}" \
    '{id:$id,type:"block",content:{terminal:$t}} + (if $s == null then {} else {size:$s} end)'
}
# space <id> <folder> <tabs-json>
space() { jq -nc --arg id "$1" --arg f "$2" --argjson t "$3" '{id:$id,name:"",folder:$f,tabs:$t}'; }

echo "== alpha: panes follow their terminals, not their old addresses =="
# Before: the A, B, C agents sat at t7, t8, t10; C's chain shells at t1, t2, t5.
# After the revive hc handed t7, t8, t10 to C's shells and A, B, C are t3, t4, t6.
row() { # <address> <cwd> <argv-json> <space> <tab>
  jq -nc --arg a "$1" --arg c "$2" --argjson v "$3" --arg sp "$4" --arg tb "$5" \
    '{address:$a,cwd:$c,argv:$v,labels:{"herdr.space":$sp,"herdr.tab":$tb},source:"hc",mode:"tui",name:null}'
}
live() { # <cwd> <argv-json> <space> <tab>
  jq -nc --arg c "$1" --argjson v "$2" --arg sp "$3" --arg tb "$4" \
    '{cwd:$c,labels:{"herdr.space":$sp,"herdr.tab":$tb},foreground:{cwd:$c,argv:$v,name:$v[0]}}'
}
snap="$(jq -nc --argjson r "[
  $(row t7 /w/a '["claude","--resume","sa"]' spA tbA),
  $(row t8 /w/b '["claude","--resume","sb"]' spB tbB),
  $(row t10 /w/c '["claude","--resume","sc"]' spC tbC1),
  $(row t1 /w/c '["chain","status"]' spC tbC2),
  $(row t2 /w/c '["chain","review"]' spC tbC2),
  $(row t5 /w/c '["chain","dev-flow"]' spC tbC3)
]" '{agents:$r}')"
jq -nc "{
  t3: $(live /w/a '["claude","--resume","sa"]' spA tbA),
  t4: $(live /w/b '["claude","--resume","sb"]' spB tbB),
  t6: $(live /w/c '["claude","--resume","sc"]' spC tbC1),
  t7: $(live /w/c '["chain","status"]' spC tbC2),
  t8: $(live /w/c '["chain","review"]' spC tbC2),
  t10: $(live /w/c '["chain","dev-flow"]' spC tbC3)
}" >"$FIX/live.json"
map="$(printf '%s' "$snap" | UPGRADE_LIVE_GETS_FILE="$FIX/live.json" python3 "$REVIVE" layout-map)"
same "$map" '{"t7":"t3","t8":"t4","t10":"t6","t1":"t7","t2":"t8","t5":"t10"}' \
  && ok "layout-map: snapshot address -> live address from the N/N matching" || bad "map=$map"

echo "== layout-map and remap drop a chain-stage row, even with a fresh chain stage live =="
chain_snap="$(jq -nc '{agents:[
  {address:"t1",cwd:"/w/c",name:"chain-501-babysit-pr",labels:{"herdr.space":"spC","herdr.tab":"tbC2"},
   argv:["bash","/opt/skillbook-chain-501/launch.sh"],source:"hc_shell",mode:"shell"},
  {address:"t2",cwd:"/w/c",name:null,labels:{"herdr.space":"spC","herdr.tab":"tbC1"},
   argv:["claude","--resume","sc"],resume_id:"sc",source:"hc",mode:"tui"}
]}')"
jq -nc '{
  t8:{cwd:"/w/c",labels:{"herdr.space":"spC","herdr.tab":"tbC1"},
      foreground:{cwd:"/w/c",argv:["claude","--resume","sc"],name:"claude"}},
  t9:{cwd:"/w/c",labels:{"herdr.space":"spC","herdr.tab":"tbC2"},
      foreground:{cwd:"/w/c",argv:["bash","/opt/skillbook-chain-501/launch.sh"],name:"bash"}}
}' >"$FIX/chain-live.json"
chain_map="$(printf '%s' "$chain_snap" | UPGRADE_LIVE_GETS_FILE="$FIX/chain-live.json" \
  python3 "$REVIVE" layout-map)"
same "$chain_map" '{"t2":"t8"}' \
  && ok "layout-map does not require a chain stage or map it to a fresh one" \
  || bad "chain map=$chain_map"
chain_doc="$(jq -nc "{spaces:[$(space spC /w/c "[$(tab tbC1 "[$(pane pA t1),$(pane pB t2)]")]")]}")"
got="$(remap "$chain_doc" "$chain_map")"
[ "$(jq -c '[.spaces[].tabs[].root | .. | objects | select(.type? == "block") | .content.terminal]' <<<"$got")" = '["t8"]' ] \
  && [ "$(jq -c '[.spaces[].tabs[].root | .. | objects | select(.id? == "pA")] | length' <<<"$got")" = 0 ] \
  && ok "remap removes the chain stage pane and keeps the revivable one" \
  || bad "chain remap got=$got"
doc="$(jq -nc "{spaces:[
  $(space spA /w/a "[$(tab tbA "[$(pane pA t7)]")]"),
  $(space spB /w/b "[$(tab tbB "[$(pane pB t8)]")]"),
  $(space spC /w/c "[$(tab tbC1 "[$(pane pC1 t10)]"),
    $(tab tbC2 "[$(pane pC2 t1 '{"weight":0.5}'),$(pane pC3 t2 '{"weight":0.5}')]"),
    $(tab tbC3 "[$(pane pC4 t5)]")]")
]}")"
want="$(jq -nc "{spaces:[
  $(space spA /w/a "[$(tab tbA "[$(pane pA t3)]")]"),
  $(space spB /w/b "[$(tab tbB "[$(pane pB t4)]")]"),
  $(space spC /w/c "[$(tab tbC1 "[$(pane pC1 t6)]"),
    $(tab tbC2 "[$(pane pC2 t7 '{"weight":0.5}'),$(pane pC3 t8 '{"weight":0.5}')]"),
    $(tab tbC3 "[$(pane pC4 t10)]")]")
]}")"
got="$(remap "$doc" "$map")"
same "$got" "$want" && ok "alpha: A -> t3, B -> t4, C -> t6, C's shells keep their tabs and order" \
  || bad "alpha got=$got"
# No pane points at a terminal of another space.
wrong="$(jq -r --slurpfile live "$FIX/live.json" '.spaces[] | .id as $sp | .tabs[].root | .. | objects
  | select(.type? == "block") | .content.terminal | select($live[0][.].labels["herdr.space"] != $sp)' <<<"$got")"
[ -z "$wrong" ] && ok "alpha: every pane's terminal carries its space's herdr.space" || bad "wrong space: $wrong"

echo "== a pane whose terminal was not revived goes; its weight goes to the pane before =="
doc="$(jq -nc "{spaces:[$(space sp1 /w "[$(tab tb1 "[$(pane p1 t1 '{"weight":0.25}'),$(pane p2 t2 '{"weight":0.75}'),$(pane p3 t3 '{"px":300}')]")]")]}")"
want="$(jq -nc "{spaces:[$(space sp1 /w "[$(tab tb1 "[$(pane p1 t11 '{"weight":1.0}'),$(pane p3 t13 '{"px":300}')]")]")]}")"
got="$(remap "$doc" '{"t1":"t11","t3":"t13"}')"
same "$got" "$want" && ok "unrevived pane removed, its share joins the previous pane" || bad "got=$got"
want="$(jq -nc "{spaces:[$(space sp1 /w "[$(tab tb1 "[$(pane p2 t12 '{"weight":1.0}'),$(pane p3 t13 '{"px":300}')]")]")]}")"
got="$(remap "$doc" '{"t2":"t12","t3":"t13"}')"
same "$got" "$want" && ok "first pane removed: its share joins the next pane" || bad "got=$got"

echo "== an emptied split collapses; the root never does =="
split="$(jq -nc --argjson a "$(pane p2 t2)" --argjson b "$(pane p3 t3)" \
  '{id:"s1",type:"column",size:{weight:0.6},children:[$a,$b]}')"
doc="$(jq -nc "{spaces:[$(space sp1 /w "[$(tab tb1 "[$(pane p1 t1 '{"weight":0.4}'),$split]")]")]}")"
want="$(jq -nc "{spaces:[$(space sp1 /w "[$(tab tb1 "[$(pane p1 t1 '{"weight":0.4}'),$(pane p2 t2 '{"weight":0.6}')]")]")]}")"
got="$(remap "$doc" '{"t1":"t1","t2":"t2"}')"
same "$got" "$want" && ok "split left with one child gives way to it at the split's size" || bad "got=$got"
# herdr-app removes pane by pane: p2's share joins p3, the column gives way to
# p3 at 0.6, then p3's 0.6 joins p1.
want="$(jq -nc "{spaces:[$(space sp1 /w "[$(tab tb1 "[$(pane p1 t1 '{"weight":1.0}')]")]")]}")"
got="$(remap "$doc" '{"t1":"t1"}')"
same "$got" "$want" && ok "emptied split goes; the tab root keeps its one pane" || bad "got=$got"

echo "== an emptied tab goes, then an emptied space =="
doc="$(jq -nc "{spaces:[
  $(space sp1 /w1 "[$(tab tb1 "[$(pane p1 t1)]"),$(tab tb2 "[$(pane p2 t2)]"),$(tab tb3 '[]')]"),
  $(space sp2 /w2 "[$(tab tb4 "[$(pane p4 t4)]")]"),
  $(space sp3 /w3 '[]')
]}")"
want="$(jq -nc "{spaces:[
  $(space sp1 /w1 "[$(tab tb1 "[$(pane p1 t1)]"),$(tab tb3 '[]')]"),
  $(space sp3 /w3 '[]')
]}")"
got="$(remap "$doc" '{"t1":"t1"}')"
same "$got" "$want" && ok "emptied tab and space removed; ones already empty are kept" || bad "got=$got"

echo "== a tab goes when no terminal or mod pane is left anywhere under its root =="
# stack <id> <children-json>
stack() { jq -nc --arg id "$1" --argjson c "$2" '{id:$id,type:"stack",children:$c}'; }
keep="$(tab tb2 "[$(pane p2 t2)]")"
doc="$(jq -nc "{spaces:[
  $(space sp1 /w1 "[$(tab tb1 "[$(stack st1 "[$(pane p1 t1)]")]")]"),
  $(space sp2 /w2 "[$keep]")
]}")"
got="$(remap "$doc" '{"t2":"t2"}')"
same "$got" "$(jq -nc "{spaces:[$(space sp2 /w2 "[$keep]")]}")" \
  && ok "a tab left with only an empty stack goes, with its space" || bad "empty stack tab: $got"
mod='{"id":"m1","type":"block","content":{"mod":"files"}}'
doc="$(jq -nc "{spaces:[$(space sp1 /w "[$(tab tb1 "[$(stack st1 "[$(pane p1 t1)]"),$(stack st2 "[$mod]")]")]")]}")"
got="$(remap "$doc" '{}')"
[ "$(jq -c '[.spaces[].tabs[].id]' <<<"$got")" = '["tb1"]' ] \
  && ok "a mod pane inside a stack keeps its tab" || bad "mod tab: $got"
float='.root.floating=[{id:"f1",content:{terminal:"t2"}}]'
doc="$(jq -nc "{spaces:[$(space sp1 /w "[$(tab tb1 "[$(stack st1 "[$(pane p1 t1)]")]" | jq -c "$float")]")]}")"
got="$(remap "$doc" '{"t2":"t9"}')"
[ "$(jq -c '[.spaces[].tabs[] | .id, .root.floating[].content.terminal]' <<<"$got")" = '["tb1","t9"]' ] \
  && ok "a surviving float keeps a tab with only an empty stack" || bad "float over empty stack: $got"
# root_block: a tab whose root is itself the pane on t1.
root_block='{id:"tb1",name:"",root:{id:"tb1",type:"block",content:{terminal:"t1"}}}'
doc="$(jq -nc "{spaces:[$(space sp1 /w "[$(jq -nc "$root_block"),$keep]")]}")"
got="$(remap "$doc" '{"t2":"t2"}')"
same "$got" "$(jq -nc "{spaces:[$(space sp1 /w "[$keep]")]}")" \
  && ok "a tab whose root is a pane that was not revived goes" || bad "root block: $got"
doc="$(jq -nc "{spaces:[$(space sp1 /w "[$(jq -nc "$root_block | $float")]")]}")"
got="$(remap "$doc" '{"t2":"t9"}')"
same "$got" '{"spaces":[{"id":"sp1","name":"","folder":"/w","tabs":[{"id":"tb1","name":"","root":
  {"id":"tb1","type":"row","children":[],"floating":[{"id":"f1","content":{"terminal":"t9"}}]}}]}]}' \
  && ok "a dead root pane becomes an empty row under its surviving float" || bad "root block with float: $got"

echo "== malformed entries and a corrupt herdr-layout.json are tolerated =="
got="$(python3 -c 'import sys; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1]); from upgrade_layout_doc import document_tab_of as f
print(f({"spaces": ["x", {"id": "sp1", "tabs": [3, {"id": "tb1", "root": {"type": "block", "content": {"terminal": "t1"}}}]}]}, "t1"))' \
  "$DIR/scripts/lib" 2>&1)"
[ "$got" = "('sp1', 'tb1')" ] && ok "a space or tab that is not an object is skipped" || bad "malformed: $got"
printf 'not json' >"$FIX/corrupt-layout.json"
printf '{}' >"$FIX/no-live.json"
got="$(printf '{"agents":[{"address":"t1","cwd":"/w","argv":["bash"],"source":"hc_shell","mode":"shell"}]}' \
  | UPGRADE_LAYOUT_FILE="$FIX/corrupt-layout.json" UPGRADE_LIVE_GETS_FILE="$FIX/no-live.json" \
    python3 "$REVIVE" assign-labels 2>&1)"
[ "$(jq -r '.agents[0].labels["herdr.tab"] | startswith("tb")' <<<"$got" 2>/dev/null)" = true ] \
  && ok "assign-labels mints a tab when herdr-layout.json is corrupt" || bad "corrupt layout: $got"

echo "== ids, names, folders, sizes and unknown fields survive =="
doc='{"version_hint":3,"spaces":[{"id":"adopt:sp:t8","name":"sample-project","folder":"/config/work/sample-project","color":"teal",
  "tabs":[{"id":"tb77","name":"agents","pinned":true,"root":{"id":"tb77","type":"column","gap":4,"children":[
    {"id":"p01","type":"block","content":{"terminal":"t8"},"size":{"px":420},"title":"main"},
    {"id":"s11","type":"row","children":[
      {"id":"p21","type":"block","content":{"terminal":"t9"}},
      {"id":"p31","type":"block","content":{"mod":"files","props":{"terminal":"t9","folder":"/w"}}}]},
    {"id":"st1","type":"stack","active":"p41","children":[
      {"id":"p41","type":"block","content":{"terminal":"t13"}},
      {"id":"p42","type":"block","content":{"terminal":"t14"}}]}],
    "floating":[{"id":"f41","content":{"terminal":"t12"},"edge":"right","align":"end"},
                {"id":"f42","content":{"terminal":"t15"},"edge":"left"}]}}]}]}'
got="$(remap "$doc" '{"t8":"t3","t9":"t8","t12":"t9","t14":"t10"}')"
want='{"version_hint":3,"spaces":[{"id":"adopt:sp:t8","name":"sample-project","folder":"/config/work/sample-project","color":"teal",
  "tabs":[{"id":"tb77","name":"agents","pinned":true,"root":{"id":"tb77","type":"column","gap":4,"children":[
    {"id":"p01","type":"block","content":{"terminal":"t3"},"size":{"px":420},"title":"main"},
    {"id":"s11","type":"row","children":[
      {"id":"p21","type":"block","content":{"terminal":"t8"}},
      {"id":"p31","type":"block","content":{"mod":"files","props":{"terminal":"t9","folder":"/w"}}}]},
    {"id":"st1","type":"stack","active":"p42","children":[
      {"id":"p42","type":"block","content":{"terminal":"t10"}}]}],
    "floating":[{"id":"f41","content":{"terminal":"t9"},"edge":"right","align":"end"}]}}]}]}'
same "$got" "$want" && ok "every key kept; mod props untouched; stack selects the next pane" || bad "got=$got"

echo "== floating panes are remapped, and go when not revived =="
[ "$(jq -c '[.. | .floating? // empty | .[] | .content.terminal]' <<<"$got")" = '["t9"]' ] \
  && ok "float t12 -> t9; float t15 (not revived) removed" || bad "floats: $got"
doc="$(jq -nc "{spaces:[$(space sp1 /w "[$(tab tb1 '[]' | jq -c '.root.floating=[{id:"f1",content:{terminal:"t1"}}]'),$(tab tb2 "[$(pane p2 t2)]")]")]}")"
got="$(remap "$doc" '{"t2":"t2"}')"
[ "$(jq -c '[.spaces[].tabs[].id]' <<<"$got")" = '["tb2"]' ] \
  && ok "a tab whose only float went is removed" || bad "float-only tab: $got"

echo "== no document: the remap returns it unchanged =="
[ "$(printf 'null' | python3 "$REVIVE" remap-layout '{"t1":"t2"}')" = null ] \
  && ok "null document stays null" || bad "null document"

echo "== post-check: panes not on a live terminal of their space =="
# mismatches <doc-json> <live-labels-json>: layout_space_mismatches, compact.
mismatches() {
  python3 -c 'import json, sys; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1]); from upgrade_layout_doc import layout_space_mismatches as m
print(json.dumps(m(json.loads(sys.argv[2]), json.loads(sys.argv[3]))))' "$DIR/scripts/lib" "$1" "$2" | jq -c .
}
doc="$(jq -nc "{spaces:[$(space sp1 /w "[$(tab tb1 "[$(pane p1 t1),$(pane p2 t2)]" | jq -c '.root.floating=[{id:"f1",content:{terminal:"t3"}}]')]")]}")"
got="$(mismatches "$doc" '{"t1":{"herdr.space":"sp1"},"t2":{"herdr.space":"sp2"},"t3":{"herdr.space":"sp1"}}')"
[ "$got" = '[{"pane":"p2","address":"t2","space":"sp1","terminal_space":"sp2"}]' ] \
  && ok "a block on another space's terminal is a mismatch; matching block and float are not" || bad "mismatch: $got"
got="$(mismatches "$doc" '{"t1":{"herdr.space":"sp1"},"t2":{}}')"
[ "$got" = '[{"pane":"p2","address":"t2","space":"sp1","terminal_space":null},{"pane":"f1","address":"t3","space":"sp1","terminal_space":null}]' ] \
  && ok "an unlabeled terminal and a float on no live terminal are mismatches" || bad "unlabeled/gone: $got"
[ "$(mismatches null '{}')" = '[]' ] && ok "no document: no mismatch" || bad "null document mismatches"

echo "== document RPC and the null-document rule =="
got="$(python3 -c 'import json, sys; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1]); from upgrade_layout_doc import read_doc, write_doc, written_doc
sent = []
def rpc(method, params):
    sent.append([method, params])
    return {"value": None, "version": 4} if method == "doc.get" else {"version": 5}
read_doc(rpc); write_doc(rpc, {"spaces": []})
print(json.dumps(sent))
print(json.dumps([written_doc(d) for d in (None, {"value": None, "version": 4}, {"value": {}, "version": 4})]))' "$DIR/scripts/lib" | jq -c .)"
want='[["doc.get",{"name":"herdr-app"}],["doc.get",{"name":"herdr-app"}],["doc.set",{"name":"herdr-app","value":{"spaces":[]},"version":4}]]
[null,null,{"value":{},"version":4}]'
[ "$got" = "$want" ] && ok "doc.get/doc.set name herdr-app; a null value is a document never written" || bad "rpc/null: $got"

# write_doc takes only the version from its read; read_doc also needs a value.
got="$(python3 -c 'import sys; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1]); from upgrade_layout_doc import DocRpcError, read_doc, write_doc
for call, get in ((lambda r: write_doc(r, {}), {"value": None}), (lambda r: write_doc(r, {}), {"version": 4}), (read_doc, {"version": 4})):
    try:
        print(call(lambda method, params: get if method == "doc.get" else {"version": 5}))
    except DocRpcError as e:
        print(e)' "$DIR/scripts/lib")"
want='doc.get failed: reply: no version
5
doc.get failed: reply: no value and version'
[ "$got" = "$want" ] && ok "a write needs only the version of doc.get; the error lines differ per caller" || bad "version-only read: $got"

echo "== assign-snapshot-labels owns the document tab and folder-space fallback =="
got="$(python3 - "$DIR/scripts/lib" <<'PY' 2>&1
import re, sys
sys.path.insert(0, sys.argv[1])
import upgrade_revive as r

def row(addr, cwd, labels=None):
    return {"address": addr, "cwd": cwd, "argv": ["grok"], "name": addr,
            "labels": labels or {}, "source": "hc", "mode": "tui"}

def doc(*panes):
    spaces = []
    for space, tab, addr in panes:
        s = next((s for s in spaces if s["id"] == space), None)
        if s is None:
            s = {"id": space, "name": "", "folder": "/w", "tabs": []}
            spaces.append(s)
        s["tabs"].append({"id": tab, "name": "", "root": {
            "id": tab, "type": "row", "children": [
                {"id": "p-" + addr, "type": "block", "content": {"terminal": addr}}]}})
    return r.written_doc({"value": {"spaces": spaces}, "version": 1})

snap = {"agents": [
    row("a1", "/w1", {"herdr.space": "spSnap"}),
    row("a2", "/w1"),
    row("b1", "/w2"),
    row("b2", "/w2"),
    row("c1", "/w3", {"herdr.tab": "tbOwn"}),
    row("c2", "/w3"),
    row("d1", "/w4"),
    row("d2", "/w4"),
    row("x1", "/w10", {"herdr.space": "spX"}),
]}
layout = doc(
    ("spDoc1", "tbDoc1", "a1"), ("spDoc1", "tbDoc1", "a2"),
    ("spDoc2", "tbDoc2", "b1"),
    ("spIgnored", "tbIgnored", "c1"),
    ("spDoc4", "tbDoc4", "d1"),
    ("spX", "tbX", "x1"),
)
out = r.assign_snapshot_labels(snap, {}, layout)
lb = {a["address"]: a["labels"] for a in out["agents"]}
# Snapshot space beats the document pane's space; a mismatched pane gives no tab.
assert lb["a1"]["herdr.space"] == "spSnap" and lb["a2"]["herdr.space"] == "spSnap", lb
assert re.fullmatch(r"tb[0-9a-f]{32}", lb["a1"]["herdr.tab"]), lb
assert re.fullmatch(r"tb[0-9a-f]{32}", lb["a2"]["herdr.tab"]), lb
assert lb["a1"]["herdr.tab"] != lb["a2"]["herdr.tab"], lb
# No snapshot space: the document pane gives space and tab; the folder sibling shares space.
assert lb["b1"]["herdr.space"] == "spDoc2" and lb["b1"]["herdr.tab"] == "tbDoc2", lb
assert lb["b2"]["herdr.space"] == "spDoc2" and re.fullmatch(r"tb[0-9a-f]{32}", lb["b2"]["herdr.tab"]), lb
# A row carrying herdr.tab keeps it and its pane gives the folder no space.
assert lb["c1"]["herdr.tab"] == "tbOwn" and re.fullmatch(r"sp[0-9a-f]{32}", lb["c1"]["herdr.space"]), lb
assert lb["c1"]["herdr.space"] == lb["c2"]["herdr.space"] != "spIgnored", lb
assert re.fullmatch(r"tb[0-9a-f]{32}", lb["c2"]["herdr.tab"]), lb
# Without herdr.tab, its pane's space is the folder space.
assert lb["d1"] == {"herdr.space": "spDoc4", "herdr.tab": "tbDoc4"}, lb
assert lb["d2"]["herdr.space"] == "spDoc4" and re.fullmatch(r"tb[0-9a-f]{32}", lb["d2"]["herdr.tab"]), lb
# A row without herdr.tab whose space equals its pane's space takes the pane's tab.
assert lb["x1"] == {"herdr.space": "spX", "herdr.tab": "tbX"}, lb
print("ok")
PY
)" && [ "$got" = "ok" ] \
  && ok "assign-snapshot-labels owns the document tab and folder-space fallback" \
  || bad "assign-snapshot-labels document/folder: $got"

echo "== assign-snapshot-labels uses matched live space and mints labels only for launch rows =="
got="$(python3 - "$DIR/scripts/lib" <<'PY' 2>&1
import re, sys
sys.path.insert(0, sys.argv[1])
import upgrade_revive as r

def row(addr, cwd, labels=None, resume=None, extra=None):
    argv = ["grok", "--resume", resume] if resume else ["grok"]
    d = {"address": addr, "cwd": cwd, "argv": argv, "name": addr,
         "labels": labels or {}, "source": "hc", "mode": "tui"}
    d.update(extra or {})
    return d

def live(cwd, labels, resume=None, name=""):
    argv = ["grok", "--resume", resume] if resume else ["grok"]
    return {"cwd": cwd, "name": name, "labels": labels,
            "foreground": {"cwd": cwd, "argv": argv, "name": "grok"}}

snap = {"agents": [
    row("e1", "/w5", resume="id-e1"),
    row("e2", "/w5"),
    row("f1", "/w6", {"herdr.space": "spSnap"}, resume="id-f1", extra={"live_address": "stale"}),
    row("f2", "/w6"),
    row("h1", "/w7", resume="id-h1"),
    row("h2", "/w7"),
    row("u1", "/w8", extra={"live_address": "stale"}),
]}
live_gets = {
    "l-e1": live("/w5", {"herdr.space": "spLive5", "herdr.tab": "tbLive5"}, "id-e1", "e1"),
    "l-f1": live("/w6", {"herdr.space": "spOtherLive", "herdr.tab": "tbOtherLive"}, "id-f1", "f1"),
    "l-h1": live("/w7", {}, "id-h1", "h1"),
}
out = r.assign_snapshot_labels(snap, live_gets, None)
by = {a["address"]: a for a in out["agents"]}
# Matched row takes the live address and the folder's live space, no minted tab;
# the launch row shares the space and mints a tab.
assert by["e1"]["live_address"] == "l-e1", by["e1"]
assert by["e1"]["labels"] == {"herdr.space": "spLive5"}, by["e1"]
assert by["e2"]["labels"]["herdr.space"] == "spLive5", by["e2"]
assert re.fullmatch(r"tb[0-9a-f]{32}", by["e2"]["labels"]["herdr.tab"]), by["e2"]
assert "live_address" not in by["e2"], by["e2"]
# Snapshot space stays on the matched row and keeps folder precedence over the live space.
assert by["f1"]["live_address"] == "l-f1", by["f1"]
assert by["f1"]["labels"] == {"herdr.space": "spSnap"}, by["f1"]
assert by["f2"]["labels"]["herdr.space"] == "spSnap", by["f2"]
assert re.fullmatch(r"tb[0-9a-f]{32}", by["f2"]["labels"]["herdr.tab"]), by["f2"]
# Matched row with no label source stays empty; a launch row is minted.
assert by["h1"]["live_address"] == "l-h1" and by["h1"]["labels"] == {}, by["h1"]
assert re.fullmatch(r"sp[0-9a-f]{32}", by["h2"]["labels"]["herdr.space"]), by["h2"]
assert re.fullmatch(r"tb[0-9a-f]{32}", by["h2"]["labels"]["herdr.tab"]), by["h2"]
# An unmatched revived row loses a stale live_address and is minted as a launch row.
assert "live_address" not in by["u1"], by["u1"]
assert re.fullmatch(r"sp[0-9a-f]{32}", by["u1"]["labels"]["herdr.space"]), by["u1"]
assert re.fullmatch(r"tb[0-9a-f]{32}", by["u1"]["labels"]["herdr.tab"]), by["u1"]
print("ok")
PY
)" && [ "$got" = "ok" ] \
  && ok "assign-snapshot-labels uses matched live space and mints labels only for launch rows" \
  || bad "assign-snapshot-labels live/mint: $got"

echo "== assign-snapshot-labels keeps chain stages out of label groups =="
got="$(python3 - "$DIR/scripts/lib" <<'PY' 2>&1
import re, sys
sys.path.insert(0, sys.argv[1])
import upgrade_revive as r

def row(addr, cwd):
    return {"address": addr, "cwd": cwd, "argv": ["grok"], "name": addr,
            "labels": {}, "source": "hc", "mode": "tui"}

chain = {"address": "cs", "cwd": "/w8",
         "argv": ["bash", "/opt/skillbook-chain-501/launch.sh"],
         "name": "chain-501-babysit-pr",
         "labels": {"herdr.space": "spChain"}, "source": "hc_shell", "mode": "shell"}
snap = {"agents": [chain, row("g1", "/w8"), row("g2", "/w8")]}
out = r.assign_snapshot_labels(snap, {}, None)
by = {a["address"]: a for a in out["agents"]}
assert by["cs"]["labels"] == {"herdr.space": "spChain"} and "live_address" not in by["cs"], by["cs"]
sp1 = by["g1"]["labels"].get("herdr.space")
assert sp1 == by["g2"]["labels"].get("herdr.space") and re.fullmatch(r"sp[0-9a-f]{32}", sp1 or ""), by
assert sp1 != "spChain", by
t1 = by["g1"]["labels"].get("herdr.tab"); t2 = by["g2"]["labels"].get("herdr.tab")
assert re.fullmatch(r"tb[0-9a-f]{32}", t1 or "") and re.fullmatch(r"tb[0-9a-f]{32}", t2 or "") and t1 != t2, by
print("ok")
PY
)" && [ "$got" = "ok" ] \
  && ok "assign-snapshot-labels keeps chain stages out of label groups" \
  || bad "assign-snapshot-labels chain group: $got"

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
