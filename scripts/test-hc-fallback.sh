#!/usr/bin/env bash
# test-hc-fallback.sh - herdr-core (hc) image fallback and PATH precedence.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
FIX="$(mktemp -d /tmp/test-hc-fb.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

IMAGE_BIN="$FIX/image-bin"
HOME_BIN="$FIX/home/.local/bin"
mkdir -p "$IMAGE_BIN" "$HOME_BIN"
printf '#!/usr/bin/env bash\necho image-hc\n' > "$IMAGE_BIN/hc"
printf '#!/usr/bin/env bash\necho home-hc\n' > "$HOME_BIN/hc"
chmod +x "$IMAGE_BIN/hc" "$HOME_BIN/hc"

echo "== PATH precedence =="
resolved="$(HOME="$FIX/home" PATH="$HOME_BIN:/usr/local/bin:/usr/bin:/bin" command -v hc)"
[ "$resolved" = "$HOME_BIN/hc" ] \
  && ok "home ~/.local/bin hc wins when present" \
  || bad "home precedence (got $resolved)"

rm -rf "$FIX/home/.local"
mkdir -p "$FIX/empty-home"
# Debian profile prepends ~/.local/bin only when the directory exists; without
# it, /usr/local/bin is where the image symlink lives.
resolved="$(HOME="$FIX/empty-home" PATH="$IMAGE_BIN:/usr/local/bin:/usr/bin:/bin" command -v hc)"
[ "$resolved" = "$IMAGE_BIN/hc" ] \
  && ok "image hc is used when home has no local bin copy" \
  || bad "image fallback (got $resolved)"

echo "== boot hc contract =="
grep -q 'ensure_hc_volume_copy' "$DIR/entrypoint.sh" \
  && ok "entrypoint refreshes the volume hc copy" \
  || bad "entrypoint missing ensure_hc_volume_copy"
if grep -qE 'hc server (start|restart)' "$DIR/entrypoint.sh"; then
  bad "entrypoint starts the hc server"
else
  ok "entrypoint does not start the hc server"
fi

echo
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
