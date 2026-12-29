# dev-profile.sh - install the dev user's login profile from skel (ADR-0018).
# Sourced by entrypoint.sh and exercised by scripts/test-hc-boot-update.sh.
#
# dev_profile_install <skel_profile> [identity_name] [warn_fn] [home_without_identity]
# Copy skel_profile to <home>/.profile when that file is absent. An existing
# .profile belongs to the user and is left in place. As root with an identity
# record, postgres_own hands the new file to that user.
#
# When ~/.bash_profile exists, that path is the login file and ~/.bash_login
# stays as it is. Otherwise ~/.bash_login is the login file when it exists.
# A regular login file that does not already source ~/.profile gets that
# block appended. A symlink or a directory is left unchanged and warned
# (ADR-0018).
#
# warn_fn is a single-argument printer; entrypoint passes log "WARN: ...".

dev_profile__profile_source_block='if [ -f "$HOME/.profile" ]; then
  . "$HOME/.profile"
fi'

# dev_profile_sources_profile <login-file>
# True when a "." or source target ends in .profile (ADR-0018).
# That covers ". \"$HOME/.profile\"" and ". ~/.profile". A longer target
# such as .profile.bak does not count.
dev_profile_sources_profile() {
  local file="$1"
  [ -f "$file" ] || return 1
  grep -Eq \
    '(^|[[:space:];])(\.|source)[[:space:]]+["'\'']?[^[:space:];"'\'']*\.profile["'\'']?([[:space:];]|$)' \
    "$file"
}

dev_profile__append_source() {
  local home="$1" login_name="$2" warn_fn="$3"
  local path="$home/$login_name"
  if [ -L "$path" ] || { [ -e "$path" ] && [ ! -f "$path" ]; }; then
    "$warn_fn" "login profile $login_name is not a regular file; left unchanged"
    return 0
  fi
  [ -f "$path" ] || return 0
  if dev_profile_sources_profile "$path"; then
    return 0
  fi
  if ! printf '\n%s\n' "$dev_profile__profile_source_block" >>"$path"; then
    "$warn_fn" "could not append .profile source to $login_name"
  fi
}

dev_profile_install() {
  local skel="$1" identity_name="${2:-}" warn_fn="${3:-:}" home_only="${4:-}"
  local home="" dest
  if [ -n "$identity_name" ]; then
    local -n profile_identity="$identity_name"
    home="${profile_identity[home]}"
  else
    home="$home_only"
  fi
  [ -n "$home" ] && [ -f "$skel" ] || return 0
  dest="$home/.profile"
  if [ ! -e "$dest" ]; then
    cp "$skel" "$dest" || return 0
    if [ "$(id -u)" -eq 0 ] && [ -n "$identity_name" ]; then
      postgres_own "$dest" "$identity_name"
    fi
  fi
  local bash_profile="$home/.bash_profile"
  local bash_login="$home/.bash_login"
  if [ -e "$bash_profile" ] || [ -L "$bash_profile" ]; then
    dev_profile__append_source "$home" .bash_profile "$warn_fn"
  elif [ -e "$bash_login" ] || [ -L "$bash_login" ]; then
    dev_profile__append_source "$home" .bash_login "$warn_fn"
  fi
}