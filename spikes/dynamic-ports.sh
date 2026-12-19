#!/usr/bin/env bash
# Drives dynamic-ports: adds and removes ports on the running node and shows
# what PipeWire sees after each step. Needs the dev shell (cc, pkg-config).
# Links room-mic into the test ports for a few seconds; removes them at the end.
set -euo pipefail
cd "$(dirname "$0")"
cc -O1 -Wall -o ./dynamic-ports dynamic-ports.c $(pkg-config --cflags --libs libpipewire-0.3)

SRC=room-mic:capture_MONO
coproc NODE { ./dynamic-ports 2>&1; }
say() { echo "$1" >&"${NODE[1]}"; sleep 0.5; }
ports() { echo "  ports:"; pw-link -io | grep '^pwnode-test' | sed 's/^/    /' || echo "    (none)"; }
links() { echo "  links:"; pw-link -l | grep -A1 '^pwnode-test' | sed 's/^/    /' || echo "    (none)"; }
show() { while read -t 0.3 -r l <&"${NODE[0]}"; do echo "  node> $l"; done; }

sleep 1; show
echo "1. started with no ports"; ports

echo "2. add audio-in a, link $SRC -> a"
say "audio-in a"; pw-link "$SRC" pwnode-test:a; sleep 2; say stats; show; ports; links

echo "3. add audio-in b while a runs, link it"
say "audio-in b"; pw-link "$SRC" pwnode-test:b; sleep 2; say stats; show; ports

echo "4. add midi-in m and midi-out o (UMP), link o -> m"
say "midi-in m"; say "midi-out o"; pw-link pwnode-test:o pwnode-test:m; sleep 2; say stats; show; ports; links

echo "5. remove a while linked"
say "rm a"; sleep 2; say stats; show; ports; links

echo "6. add a again (same name)"
say "audio-in a"; sleep 2; say stats; show; ports; links

echo "7. port formats"
pw-cli ls Port | grep -B1 -A8 'pwnode-test' | grep -E 'port.name|format.dsp|port.direction' | sed 's/^/    /' || true

exec {NODE[1]}>&-
wait
echo done
