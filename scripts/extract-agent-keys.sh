# extract-agent-keys.sh - the canonical parser for the injected-key whitelist
# in an entrypoint. Consumed twice: by check-consistency.sh (against the repo
# copy) and embedded into verify.sh's remote payload (against the installed
# copy on the live server). docker/settings-api/publish-env.mjs mirrors this
# parser for the boot writer; their block-shape parity is pinned by
# scripts/test-settings-shared-helpers.sh.
extract_agent_keys() { # <entrypoint path>
  awk '
    function emit(text) {
      gsub(/\\/, " ", text)
      printf "%s ", text
    }
    !inside && /^AGENT_ENV_VARS="/ {
      inside = 1
      text = $0
      sub(/^AGENT_ENV_VARS="/, "", text)
      quote = index(text, "\"")
      if (quote > 0) { emit(substr(text, 1, quote - 1)); exit }
      emit(text)
      next
    }
    inside {
      quote = index($0, "\"")
      if (quote > 0) { emit(substr($0, 1, quote - 1)); exit }
      emit($0)
    }
  ' "$1" | tr -s '[:space:]' '\n' | grep -E '^[A-Z_]+$' | LC_ALL=C sort -u
}
