#!/usr/bin/env bash
# Starts agent-tui in the current directory, with the Ollama of another machine.
# It is reached through an SSH tunnel, which is closed again at the end.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: remote.sh [<user>@]<host> [<agent-tui arguments>]

  remote.sh mac-mini.local --model qwen3

Set these instead of repeating yourself:
  AGENT_TUI_REMOTE        The host, if the first argument is not one
  AGENT_TUI_REMOTE_PORT   Port of Ollama on that machine, 11434 by default
USAGE
}

fail() {
    echo "remote.sh: $*" >&2
    exit 1
}

case "${1:-}" in
    -h | --help) usage; exit ;;
    "" | -*) remote="${AGENT_TUI_REMOTE:-}" ;;
    *) remote="$1"; shift ;;
esac
if [ -z "$remote" ]; then
    usage >&2
    exit 2
fi
remote_port="${AGENT_TUI_REMOTE_PORT:-11434}"

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
app="$repo/zig-out/bin/agent-tui"
if [ ! -x "$app" ]; then
    echo "Building agent-tui..." >&2
    (cd "$repo" && zig build -Doptimize=ReleaseSafe)
fi

# The path of a socket has to be short, more so than $TMPDIR is on macOS.
dir="$(mktemp -d /tmp/agent-tui.XXXXXX)"
close() {
    if [ -S "$dir/ssh" ]; then ssh -S "$dir/ssh" -O exit -- "$remote" 2>/dev/null || true; fi
    rm -rf "$dir"
}
trap close EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# Any free port, since an Ollama on this machine may have the usual one.
port=""
for _ in 1 2 3 4 5; do
    try=$((20000 + RANDOM % 20000))
    # Goes to the background once it is logged in and forwards the port.
    if ssh -f -N -M -S "$dir/ssh" -o ControlPersist=no -o ExitOnForwardFailure=yes -o ConnectTimeout=10 \
        -o ServerAliveInterval=15 -L "127.0.0.1:$try:127.0.0.1:$remote_port" -- "$remote" 2>"$dir/error"; then
        port="$try"
        break
    fi
    grep -qi "forward\|address already in use" "$dir/error" || break
done
if [ -z "$port" ]; then
    cat "$dir/error" >&2
    fail "cannot connect to $remote. Is it awake?"
fi

curl -fsS -m 10 "http://127.0.0.1:$port/api/version" >/dev/null 2>&1 ||
    fail "$remote is there, but Ollama does not answer on its port $remote_port. Is it running?"

"$app" --host "127.0.0.1:$port" "$@"
