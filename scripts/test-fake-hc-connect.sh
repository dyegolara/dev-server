#!/usr/bin/env bash
# test-fake-hc-connect.sh - the fake hc answers `hc connect` doc.get/doc.set.
# Shapes match herdr-core crates/herdr-core/src/api/doc.rs: a never-written
# name reads {"value":null,"version":0}; doc.set is a compare-and-set that
# answers error.data.kind "conflict" on a stale version.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
FIX="$(mktemp -d /tmp/test-fake-hc-connect.XXXXXX)"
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

# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
HC="$FIX/bin/hc"
D="$FIX/hc"
mkdir -p "$FIX/bin"
write_fake_hc_resume_fixtures "$HC" "$D"

rpc() { printf '%s\n' "$@" | "$HC" connect; }
get_req='{"jsonrpc":"2.0","id":1,"method":"doc.get","params":{"name":"herdr-app"}}'
set_req() { # <id> <value-json> <version>
  jq -nc --argjson id "$1" --argjson v "$2" --argjson ver "$3" \
    '{jsonrpc:"2.0",id:$id,method:"doc.set",params:{name:"herdr-app",value:$v,version:$ver}}'
}

echo "== never-written document reads null at version 0 =="
out="$(rpc "$get_req")"
[ "$(jq -c '.result' <<<"$out")" = '{"value":null,"version":0}' ] && [ "$(jq '.id' <<<"$out")" = 1 ] \
  && ok "missing document is null at version 0" || bad "missing document: $out"

echo "== seeded document reads back value and version =="
fake_hc_doc_seed "$D" herdr-app '{"spaces":[{"id":"spA","tabs":[]}]}' 152
out="$(rpc "$get_req")"
[ "$(jq -c '.result' <<<"$out")" = '{"value":{"spaces":[{"id":"spA","tabs":[]}]},"version":152}' ] \
  && ok "doc.get answers the seeded document" || bad "doc.get: $out"

echo "== doc.set with a stale version answers conflict =="
out="$(rpc "$(set_req 2 '{"spaces":[]}' 151)")"
[ "$(jq -r '.error.data.kind' <<<"$out")" = conflict ] && [ "$(jq '.error.code' <<<"$out")" = -32000 ] \
  && [ "$(jq -r '.error.message' <<<"$out")" = 'document "herdr-app" is at version 152, not 151' ] \
  && ok "stale doc.set is a conflict" || bad "stale doc.set: $out"
[ "$(jq -c '.version' "$D/docs/herdr-app.json")" = 152 ] \
  && ok "conflict leaves the document unchanged" || bad "conflict wrote: $(cat "$D/docs/herdr-app.json")"

echo "== doc.set with the current version bumps it =="
out="$(rpc "$(set_req 3 '{"spaces":[]}' 152)")"
[ "$(jq -c '.result' <<<"$out")" = '{"version":153}' ] && ok "doc.set answers the next version" || bad "doc.set: $out"
[ "$(jq -c . "$D/docs/herdr-app.json")" = '{"value":{"spaces":[]},"version":153}' ] \
  && ok "doc.set stored value and version" || bad "stored: $(cat "$D/docs/herdr-app.json")"

echo "== several requests on one connection answer in order =="
out="$(rpc "$get_req" "$(set_req 5 '{"spaces":[1]}' 153)" "$get_req")"
[ "$(jq -sc 'map(.result.version)' <<<"$out")" = '[153,154,154]' ] \
  && ok "replies come one per line, in order" || bad "ordered replies: $out"

echo "== another writer forces the next doc.set to conflict =="
fake_hc_doc_seed "$D" herdr-app '{"spaces":[]}' 7
echo 1 >"$D/doc_set_races"
out="$(rpc "$(set_req 6 '{"spaces":[2]}' 7)" "$(set_req 7 '{"spaces":[2]}' 8)")"
[ "$(jq -sc 'map(.error.data.kind // .result.version)' <<<"$out")" = '["conflict",9]' ] \
  && ok "a raced doc.set conflicts once, the retry at the new version lands" || bad "race: $out"

echo "== unknown method answers unknown_method =="
out="$(rpc '{"jsonrpc":"2.0","id":9,"method":"doc.nope","params":{}}')"
[ "$(jq -r '.error.data.kind' <<<"$out")" = unknown_method ] && ok "unknown method error" || bad "unknown: $out"

echo "== every request is logged =="
fake_hc_doc_seed "$D" herdr-app '{"spaces":[]}' 1
: >"$D/connect.log"
rpc "$get_req" "$(set_req 2 '{"spaces":[]}' 1)" >/dev/null
[ "$(jq -sc 'map(.method)' "$D/connect.log")" = '["doc.get","doc.set"]' ] \
  && [ "$(jq -sc 'map(select(.method=="doc.set"))[0].params.version' "$D/connect.log")" = 1 ] \
  && ok "connect.log holds each request as one JSON line" || bad "connect.log: $(cat "$D/connect.log")"
grep -qx 'connect' "$D/calls.log" && ok "calls.log records the connect" || bad "calls.log: $(cat "$D/calls.log")"

echo "== connect can fail or answer a raw reply =="
touch "$D/connect_fails"
rc=0; out="$(rpc "$get_req" 2>&1)" || rc=$?
[ "$rc" -ne 0 ] && ok "connect_fails makes connect exit non-zero" || bad "connect_fails rc=$rc out=$out"
rm -f "$D/connect_fails"
printf 'not json\n' >"$D/connect_raw"
out="$(rpc "$get_req")"
[ "$out" = 'not json' ] && ok "connect_raw replaces the reply" || bad "connect_raw: $out"
rm -f "$D/connect_raw"

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
