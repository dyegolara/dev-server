# hc-volume.sh - refresh the volume-local herdr-core copy at boot (ADR-0018).
# Sourced by entrypoint.sh and exercised by scripts/test-hc-boot-update.sh.
#
# hc_volume_refresh <home_dir> <image_core> <identity_name> <log_fn> <warn_fn>
# log_fn / warn_fn are single-argument message printers (entrypoint log / WARN).
hc_volume_refresh() {
  local home="$1" image_core="$2" identity_name="$3"
  local log_fn="$4" warn_fn="$5"
  local vol="$home/.local/bin"
  [ -x "$image_core" ] || { "$warn_fn" "hc image fallback missing (image gap?)"; return 0; }
  mkdir -p "$vol"
  if [ "$(id -u)" -eq 0 ]; then
    postgres_own "$home/.local" "$identity_name" -R
  fi
  if [ ! -x "$vol/herdr-core" ]; then
    if ! postgres_run_as "$identity_name" install -m 755 "$image_core" "$vol/herdr-core"; then
      "$warn_fn" "hc update failed; image /usr/local/bin/hc remains on PATH when no home copy"
      return 0
    fi
  fi
  if [ ! -e "$vol/hc" ] && [ -x "$vol/herdr-core" ]; then
    postgres_run_as "$identity_name" ln -sfn herdr-core "$vol/hc"
  fi
  if ! postgres_run_as "$identity_name" env PATH="$vol:/usr/bin:/bin" hc update >/dev/null 2>&1; then
    "$warn_fn" "hc update failed; image /usr/local/bin/hc remains on PATH when no home copy"
  else
    "$log_fn" "hc volume copy refreshed under ${vol#"$home"/}"
  fi
}
