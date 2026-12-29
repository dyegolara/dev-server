#!/usr/bin/env bash
# preview - print the ssh -L command that shows a service running in this
# dev-server. Runs inside the container; the command it prints is for the
# operator's machine. Also validates the two things that silently break a
# forward: sshd port forwarding disabled, and nothing listening on the port.
#
# Usage: preview <port> [bind-host]
# Overrides (when the derived values are not what the operator needs):
#   PREVIEW_HOST  PREVIEW_SSH_PORT  PREVIEW_USER
set -u

PORT="${1:-}"
BIND="${2:-127.0.0.1}"
case "$PORT" in
  ''|*[!0-9]*) echo "usage: preview <port> [bind-host]" >&2; exit 2 ;;
esac
SSHD_DIR="${PREVIEW_SSHD_DIR:-/etc/ssh}"

if grep -rsqE '^[[:space:]]*AllowTcpForwarding[[:space:]]+no' \
     "$SSHD_DIR/sshd_config" "$SSHD_DIR/sshd_config.d" 2>/dev/null; then
  echo "preview: port forwarding is disabled by sshd (AllowTcpForwarding no)" >&2
  exit 1
fi

if ! (exec 3<>"/dev/tcp/$BIND/$PORT") 2>/dev/null; then
  echo "preview: nothing listening on $BIND:$PORT inside the container" >&2
  echo "         start the app bound to $BIND (not to another interface) and retry" >&2
  exit 1
fi

user="${PREVIEW_USER:-${USER:-$(id -un)}}"
forward_host="$BIND"
case "$BIND" in *:*) forward_host="[$BIND]" ;; esac
host="${PREVIEW_HOST:-}"
ssh_port="${PREVIEW_SSH_PORT:-}"
note=""
if [ -n "${SSH_CONNECTION:-}" ]; then
  [ -n "$host" ] || host="$(printf '%s' "$SSH_CONNECTION" | awk '{print $3}')"
  [ -n "$ssh_port" ] || ssh_port="$(printf '%s' "$SSH_CONNECTION" | awk '{print $4}')"
else
  note="  (this is not an ssh session: fill in the host and port of your server)"
fi
[ -n "$host" ] || host="<host>"
[ -n "$ssh_port" ] || ssh_port="<ssh-port>"
case "$host" in
  10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*)
    note="  (that is the container-side address: if you reach this server through a
   published port, override with PREVIEW_HOST=<host> PREVIEW_SSH_PORT=<port>)" ;;
esac

cat <<EOF
Forward the service to your machine:

    ssh -L $PORT:$forward_host:$PORT -p $ssh_port $user@$host

Then open http://localhost:$PORT$note
EOF
