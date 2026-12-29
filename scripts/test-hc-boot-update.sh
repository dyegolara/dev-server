#!/usr/bin/env bash
# test-hc-boot-update.sh - volume hc refresh at boot (ADR-0018).
# The dev-login case skips when the skel profile does not prepend ~/.local/bin
# (ADR-0013). HC_BOOT_SKEL_PROFILE selects that file; default is
# /etc/skel/.profile.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/docker/postgres.sh"
# shellcheck disable=SC1091
. "$DIR/docker/hc-volume.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
FIX="$(mktemp -d /tmp/test-hc-boot.XXXXXX)"
trap 'chmod -R u+w "$FIX" 2>/dev/null || true; rm -rf "$FIX"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

write_hc() { # <dir> <update-rc>
  local dir="$1" rc="$2"
  mkdir -p "$dir"
  write_fake_hc "$dir/herdr-core" "0.0.0-test" "$rc" 1
  ln -sfn herdr-core "$dir/hc"
}

BOOT_LOG=()
BOOT_WARN=()
boot_log()  { BOOT_LOG+=("$1"); }
boot_warn() { BOOT_WARN+=("$1"); }

postgres_identity DEV_USER_IDENTITY uid="$(id -u)" gid="$(id -g)" home="$FIX/home"
IMAGE_BIN="$FIX/opt/herdr-core/bin"
write_hc "$IMAGE_BIN" 0

echo "== first boot copies then updates =="
hc_volume_refresh "$FIX/home" "$IMAGE_BIN/herdr-core" DEV_USER_IDENTITY boot_log boot_warn
[ -x "$FIX/home/.local/bin/herdr-core" ] \
  && ok "bootstrap left herdr-core in the volume" \
  || bad "missing volume herdr-core"
[ -L "$FIX/home/.local/bin/hc" ] \
  && ok "boot linked hc in the volume" \
  || bad "missing volume hc symlink"
printf '%s\n' "${BOOT_LOG[@]}" | grep -q 'refreshed under .local/bin' \
  && ok "successful update is logged" \
  || bad "refresh log missing: ${BOOT_LOG[*]}"

echo "== failed update still reaches sshd contract =="
rm -rf "$FIX/home2"
mkdir -p "$FIX/home2"
postgres_identity DEV2 uid="$(id -u)" gid="$(id -g)" home="$FIX/home2"
BOOT_LOG=(); BOOT_WARN=()
write_hc "$FIX/image2/bin" 1
hc_volume_refresh "$FIX/home2" "$FIX/image2/bin/herdr-core" DEV2 boot_log boot_warn
refresh_rc=$?
[ "$refresh_rc" -eq 0 ] \
  && ok "failed update returns to boot" \
  || bad "failed update aborted boot (exit $refresh_rc)"
printf '%s\n' "${BOOT_WARN[@]}" | grep -q 'hc update failed' \
  && ok "failed update logs WARN and continues" \
  || bad "WARN missing: ${BOOT_WARN[*]}"

echo "== symlink guard is written once =="
guard_lines=$(grep -c '\[ ! -e "\$vol/hc" \] && \[ -x "\$vol/herdr-core" \]' "$DIR/docker/hc-volume.sh")
[ "$guard_lines" -eq 1 ] \
  && ok "the hc symlink guard is written once" \
  || bad "the hc symlink guard is written $guard_lines times"

echo "== executable herdr-core and no hc link =="
rm -rf "$FIX/home3"
mkdir -p "$FIX/home3/.local/bin"
install -m 755 "$IMAGE_BIN/herdr-core" "$FIX/home3/.local/bin/herdr-core"
postgres_identity DEV3 uid="$(id -u)" gid="$(id -g)" home="$FIX/home3"
BOOT_LOG=(); BOOT_WARN=()
hc_volume_refresh "$FIX/home3" "$IMAGE_BIN/herdr-core" DEV3 boot_log boot_warn
link_target="$(readlink "$FIX/home3/.local/bin/hc" 2>/dev/null || true)"
[ -L "$FIX/home3/.local/bin/hc" ] && [ "$link_target" = "herdr-core" ] \
  && ok "boot linked hc to herdr-core" \
  || bad "hc link target (got ${link_target:-missing})"

echo "== dev login shell resolves volume hc =="
# shellcheck disable=SC1091
. "$DIR/docker/dev-profile.sh"
profile_warn() { PROFILE_WARN+=("$1"); }
PROFILE_WARN=()
skel_profile="${HC_BOOT_SKEL_PROFILE:-/etc/skel/.profile}"
if grep -q '\.local/bin' "$skel_profile" 2>/dev/null; then
  ok "skel profile prepends ~/.local/bin when it exists"
  rm -rf "$FIX/home-no-owner"
  mkdir -p "$FIX/home-no-owner"
  dev_profile_install "$skel_profile" "" profile_warn "$FIX/home-no-owner"
  [ -f "$FIX/home-no-owner/.profile" ] \
    && ok "install without an identity record still copies the skel profile" \
    || bad "no-owner install left no ~/.profile"
  postgres_identity PROFILE_HOME uid="$(id -u)" gid="$(id -g)" home="$FIX/home"
  dev_profile_install "$skel_profile" PROFILE_HOME profile_warn
  # Login shell: /etc/profile sets PATH, then ~/.profile. Do not export PATH.
  resolved="$(env -i HOME="$FIX/home" /bin/bash --login -c 'command -v hc')"
  [ "$resolved" = "$FIX/home/.local/bin/hc" ] \
    && ok "dev login shell resolves command -v hc to ~/.local/bin/hc" \
    || bad "login shell hc (got ${resolved:-<empty>})"
else
  echo "SKIP: skel profile missing ~/.local/bin prepend"
fi
grep -q 'dev_profile_install /etc/skel/.profile DEV_USER_IDENTITY' "$DIR/entrypoint.sh" \
  && ok "account creation installs the skel profile" \
  || bad "entrypoint does not install /etc/skel/.profile"

echo "== no home copy leaves the image hc =="
mkdir -p "$FIX/home4/.local/bin" "$FIX/usr/local/bin"
chmod a-w "$FIX/home4/.local/bin"
postgres_identity DEV4 uid="$(id -u)" gid="$(id -g)" home="$FIX/home4"
BOOT_LOG=(); BOOT_WARN=()
write_hc "$FIX/image3/bin" 1
hc_volume_refresh "$FIX/home4" "$FIX/image3/bin/herdr-core" DEV4 boot_log boot_warn 2>/dev/null
refresh_rc=$?
chmod u+w "$FIX/home4/.local/bin"
[ "$refresh_rc" -eq 0 ] \
  && ok "update with no home copy still returns to boot" \
  || bad "no-copy update aborted boot (exit $refresh_rc)"
[ ! -e "$FIX/home4/.local/bin/hc" ] \
  && ok "failed bootstrap left no home hc" \
  || bad "home hc appeared despite an unwritable bin dir"
printf '#!/bin/sh\nexit 0\n' > "$FIX/usr/local/bin/hc"
chmod +x "$FIX/usr/local/bin/hc"
postgres_identity PROFILE4 uid="$(id -u)" gid="$(id -g)" home="$FIX/home4"
dev_profile_install /etc/skel/.profile PROFILE4 profile_warn
# Same order as /etc/profile: the image directory is first. Home is not on PATH
# until ~/.profile prepends it, and only when that directory exists.
resolved="$(
  HOME="$FIX/home4" \
  PATH="$FIX/usr/local/bin:/usr/bin:/bin" \
  /bin/bash --noprofile --norc -c '. "$HOME/.profile"; command -v hc'
)"
[ "$resolved" = "$FIX/usr/local/bin/hc" ] \
  && ok "command -v hc resolves the image binary when no home copy exists" \
  || bad "image hc (got ${resolved:-<empty>})"

mkdir -p "$FIX/home-kept"
printf 'user profile\n' > "$FIX/home-kept/.profile"
postgres_identity PROFILE_KEPT uid="$(id -u)" gid="$(id -g)" home="$FIX/home-kept"
dev_profile_install /etc/skel/.profile PROFILE_KEPT profile_warn
grep -qx 'user profile' "$FIX/home-kept/.profile" \
  && ok "an existing ~/.profile is left in place" \
  || bad "dev_profile_install replaced ~/.profile"

if [ -n "${HC_BOOT_SKEL_PROFILE:-}" ]; then
  echo "== bash_profile append cases skipped in skel-fixture child run =="
else
echo "== bash_profile sources ~/.profile =="
rm -rf "$FIX/home-bp"
mkdir -p "$FIX/home-bp/.local/bin"
write_hc "$FIX/home-bp/.local/bin" 0
printf '# user bash_profile\n' > "$FIX/home-bp/.bash_profile"
postgres_identity PROFILE_BP uid="$(id -u)" gid="$(id -g)" home="$FIX/home-bp"
dev_profile_install "$skel_profile" PROFILE_BP profile_warn
resolved="$(env -i HOME="$FIX/home-bp" /bin/bash --login -c 'command -v hc')"
[ "$resolved" = "$FIX/home-bp/.local/bin/hc" ] \
  && ok "login shell with ~/.bash_profile resolves volume hc" \
  || bad "bash_profile login hc (got ${resolved:-<empty>})"
append_count="$(grep -c '\. "\$HOME/.profile"' "$FIX/home-bp/.bash_profile" || true)"
[ "$append_count" -eq 1 ] \
  && ok "boot appends the .profile source block once" \
  || bad "append count on .bash_profile ($append_count)"

echo "== bash_login when .bash_profile is absent =="
rm -rf "$FIX/home-bl"
mkdir -p "$FIX/home-bl/.local/bin"
write_hc "$FIX/home-bl/.local/bin" 0
printf '# user bash_login\n' > "$FIX/home-bl/.bash_login"
postgres_identity PROFILE_BL uid="$(id -u)" gid="$(id -g)" home="$FIX/home-bl"
dev_profile_install "$skel_profile" PROFILE_BL profile_warn
grep -q '\. "\$HOME/.profile"' "$FIX/home-bl/.bash_login" \
  && ok "boot appends the source block to .bash_login" \
  || bad ".bash_login missing source block"
[ ! -f "$FIX/home-bl/.bash_profile" ] \
  && ok "boot leaves absent .bash_profile alone" \
  || bad ".bash_profile appeared"

echo "== bash_login left alone when .bash_profile exists =="
rm -rf "$FIX/home-both"
mkdir -p "$FIX/home-both"
printf 'profile\n' > "$FIX/home-both/.bash_profile"
printf 'login\n' > "$FIX/home-both/.bash_login"
postgres_identity PROFILE_BOTH uid="$(id -u)" gid="$(id -g)" home="$FIX/home-both"
dev_profile_install /etc/skel/.profile PROFILE_BOTH profile_warn
grep -qx 'login' "$FIX/home-both/.bash_login" \
  && ok "boot leaves .bash_login alone when .bash_profile exists" \
  || bad ".bash_login changed with .bash_profile present"

echo "== symlink login file is left alone =="
rm -rf "$FIX/home-sym"
mkdir -p "$FIX/home-sym"
ln -s /etc/hosts "$FIX/home-sym/.bash_profile"
PROFILE_WARN=()
postgres_identity PROFILE_SYM uid="$(id -u)" gid="$(id -g)" home="$FIX/home-sym"
dev_profile_install /etc/skel/.profile PROFILE_SYM profile_warn
printf '%s\n' "${PROFILE_WARN[@]}" | grep -q 'not a regular file' \
  && ok "symlink .bash_profile logs a warning and stays unchanged" \
  || bad "symlink warning missing: ${PROFILE_WARN[*]}"

echo "== directory login file is left alone =="
rm -rf "$FIX/home-dir"
mkdir -p "$FIX/home-dir/.bash_profile"
printf 'login\n' > "$FIX/home-dir/.bash_login"
PROFILE_WARN=()
postgres_identity PROFILE_DIR uid="$(id -u)" gid="$(id -g)" home="$FIX/home-dir"
dev_profile_install /etc/skel/.profile PROFILE_DIR profile_warn
[ -d "$FIX/home-dir/.bash_profile" ] \
  && ok "a directory .bash_profile stays a directory" \
  || bad "directory .bash_profile was replaced"
grep -qx 'login' "$FIX/home-dir/.bash_login" \
  && ok "boot leaves .bash_login alone when .bash_profile is a directory" \
  || bad ".bash_login changed while .bash_profile is a directory"
printf '%s\n' "${PROFILE_WARN[@]}" | grep -qx 'login profile .bash_profile is not a regular file; left unchanged' \
  && ok "directory .bash_profile logs the not-a-regular-file warning" \
  || bad "directory warning missing: ${PROFILE_WARN[*]}"

echo "== dangling symlink login file is left alone =="
rm -rf "$FIX/home-dangling"
mkdir -p "$FIX/home-dangling"
ln -s "$FIX/home-dangling/missing" "$FIX/home-dangling/.bash_profile"
printf 'login\n' > "$FIX/home-dangling/.bash_login"
PROFILE_WARN=()
postgres_identity PROFILE_DANGLE uid="$(id -u)" gid="$(id -g)" home="$FIX/home-dangling"
dev_profile_install /etc/skel/.profile PROFILE_DANGLE profile_warn
[ -L "$FIX/home-dangling/.bash_profile" ] && [ ! -e "$FIX/home-dangling/.bash_profile" ] \
  && ok "a dangling .bash_profile stays a dangling symlink" \
  || bad "dangling .bash_profile was replaced"
grep -qx 'login' "$FIX/home-dangling/.bash_login" \
  && ok "boot leaves .bash_login alone when .bash_profile is a dangling symlink" \
  || bad ".bash_login changed while .bash_profile is a dangling symlink"
printf '%s\n' "${PROFILE_WARN[@]}" | grep -qx 'login profile .bash_profile is not a regular file; left unchanged' \
  && ok "dangling .bash_profile logs the not-a-regular-file warning" \
  || bad "dangling symlink warning missing: ${PROFILE_WARN[*]}"

echo "== existing source is not duplicated =="
rm -rf "$FIX/home-has"
mkdir -p "$FIX/home-has"
printf 'if [ -f "$HOME/.profile" ]; then . "$HOME/.profile"; fi\n' > "$FIX/home-has/.bash_profile"
lines_before="$(wc -l < "$FIX/home-has/.bash_profile")"
PROFILE_WARN=()
postgres_identity PROFILE_HAS uid="$(id -u)" gid="$(id -g)" home="$FIX/home-has"
dev_profile_install /etc/skel/.profile PROFILE_HAS profile_warn
lines_after="$(wc -l < "$FIX/home-has/.bash_profile")"
[ "$lines_before" -eq "$lines_after" ] \
  && ok "boot recognizes an existing .profile source" \
  || bad "duplicated source (lines $lines_before -> $lines_after)"

echo "== a source target must end in .profile =="
rm -rf "$FIX/home-src"
mkdir -p "$FIX/home-src"
printf 'source /opt/app/.profile\n' > "$FIX/home-src/.bash_profile"
lines_before="$(wc -l < "$FIX/home-src/.bash_profile")"
postgres_identity PROFILE_SRC uid="$(id -u)" gid="$(id -g)" home="$FIX/home-src"
dev_profile_install /etc/skel/.profile PROFILE_SRC profile_warn
lines_after="$(wc -l < "$FIX/home-src/.bash_profile")"
[ "$lines_before" -eq "$lines_after" ] \
  && ok "source of a path ending in .profile is already present" \
  || bad "appended despite a .profile target (lines $lines_before -> $lines_after)"

rm -rf "$FIX/home-src-wide"
mkdir -p "$FIX/home-src-wide"
printf 'source "$HOME/.profile.extra"\n' > "$FIX/home-src-wide/.bash_profile"
postgres_identity PROFILE_WIDE uid="$(id -u)" gid="$(id -g)" home="$FIX/home-src-wide"
dev_profile_install /etc/skel/.profile PROFILE_WIDE profile_warn
grep -q '\. "\$HOME/.profile"' "$FIX/home-src-wide/.bash_profile" \
  && ok "a target that only contains .profile still receives the source block" \
  || bad "boot skipped the append for a wider .profile target"

rm -rf "$FIX/home-dot"
mkdir -p "$FIX/home-dot"
printf '. ~/.profile\n' > "$FIX/home-dot/.bash_profile"
lines_before="$(wc -l < "$FIX/home-dot/.bash_profile")"
postgres_identity PROFILE_DOT uid="$(id -u)" gid="$(id -g)" home="$FIX/home-dot"
dev_profile_install /etc/skel/.profile PROFILE_DOT profile_warn
lines_after="$(wc -l < "$FIX/home-dot/.bash_profile")"
[ "$lines_before" -eq "$lines_after" ] \
  && ok "dot of ~/.profile is already present" \
  || bad "appended despite . ~/.profile (lines $lines_before -> $lines_after)"

rm -rf "$FIX/home-dot-bak"
mkdir -p "$FIX/home-dot-bak"
printf '. ~/.profile.bak\n' > "$FIX/home-dot-bak/.bash_profile"
postgres_identity PROFILE_DOTBAK uid="$(id -u)" gid="$(id -g)" home="$FIX/home-dot-bak"
dev_profile_install /etc/skel/.profile PROFILE_DOTBAK profile_warn
grep -q '\. "\$HOME/.profile"' "$FIX/home-dot-bak/.bash_profile" \
  && ok "a . ~/.profile.bak target still receives the source block" \
  || bad "boot skipped the append for . ~/.profile.bak"

grep -q 'chown -R.*vol_identity' "$DIR/docker/hc-volume.sh" \
  && bad "hc refresh still unpacks identity for chown" \
  || ok "hc refresh ownership goes through postgres_own"
fi

adr="$DIR/docs/adr/0018-boot-runs-hc-update.md"
grep -q '/opt/herdr-core/bin/herdr-core' "$adr" \
  && grep -q '/etc/skel/.profile' "$adr" \
  && grep -q 'hc update failed; image /usr/local/bin/hc remains on PATH when no home copy' "$adr" \
  && grep -q 'dev_profile_sources_profile' "$adr" \
  && grep -q 'not a regular file' "$adr" \
  && ok "ADR-0018 records the copy, profile, source recognition, and warnings" \
  || bad "ADR-0018 dropped required boot profile detail"

# This host's /etc/skel/.profile already prepends ~/.local/bin, so the run
# above cannot show the skip. A profile fixture is the missing prepend.
if [ -z "${HC_BOOT_SKEL_PROFILE:-}" ]; then
  echo "== missing skel prepend skips once =="
  printf '%s\n' '# profile without a private bin directory on PATH' > "$FIX/skel-no-prepend"
  child="$(HC_BOOT_SKEL_PROFILE="$FIX/skel-no-prepend" bash "$0" 2>&1)"
  child_rc=$?
  skip_lines="$(printf '%s\n' "$child" | grep -c '^SKIP:' || true)"
  [ "$child_rc" -eq 0 ] && [ "$skip_lines" -eq 1 ] \
    && printf '%s\n' "$child" | grep -qx 'SKIP: skel profile missing ~/.local/bin prepend' \
    && ok "a skel profile without the prepend skips that case once" \
    || bad "missing prepend skip (rc=$child_rc skips=$skip_lines)"
fi

echo
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
