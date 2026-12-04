#!/bin/sh
# Usage: sh osc7577-report.sh OWNER_PID COMMAND [ARG ...]
# Report on behalf of a still-running process attached to this tty.
set +ax
set -eu
unset token
token=${OSC7577_TOKEN:?OSC 7577 unavailable}
unset OSC7577_TOKEN
pid=$1; shift
test "$#" -gt 0
encode() { printf '%s' "$1" | base64 | tr -d '\n'; }
argv= sep=
for arg do
    argv=$argv$sep$(encode "$arg")
    sep=,
done
body="pid=$pid:time=$(date +%s):argv=$argv:cwd=$(encode "$(pwd -P)")"
# printf is a shell builtin. Neither argv nor the hash tool's environment
# contains the credential; its stdin is the exact authenticated byte string.
mac=$(printf '%s:%s' "$body" "$token" | shasum -a 256)
printf '\033]7577;%s:mac=%s\033\\' "$body" "${mac%% *}" >/dev/tty
