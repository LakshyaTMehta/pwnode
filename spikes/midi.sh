#!/usr/bin/env bash
# Live test of MIDI 2.0 ports: runs examples/midi.zig as node "pwnode-midi" and
# links out -> direct (pure UMP) and out -> ALSA Midi Through -> thru (MIDI 1.0
# round trip). Needs the dev shell.
set -euo pipefail
cd "$(dirname "$0")/.."
THRU_IN="Midi-Bridge:Midi Through: Port-0 (playback)"
THRU_OUT="Midi-Bridge:Midi Through: Port-0 (capture)"

zig build
PWNODE_DEBUG=${PWNODE_DEBUG:-} ./zig-out/bin/midi "${1:-4}" &
pid=$!
for _ in $(seq 50); do pw-link -i | grep -q '^pwnode-midi:thru$' && break; sleep 0.1; done
pw-link pwnode-midi:out pwnode-midi:direct
pw-link pwnode-midi:out "$THRU_IN"
pw-link "$THRU_OUT" pwnode-midi:thru
echo "linked"
wait $pid
echo "exit: $?"
