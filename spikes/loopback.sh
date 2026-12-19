#!/usr/bin/env bash
# Live test of audio ports: runs examples/loopback.zig as node "pwnode-test",
# links room-mic -> pwnode-test:in and pwnode-test:out -> pwnode-test:back,
# and lets it churn ports for SECONDS. Needs the dev shell.
set -euo pipefail
cd "$(dirname "$0")/.."
SECONDS_TO_RUN=${1:-8}
SRC=${SRC:-room-mic:capture_MONO}

zig build
./zig-out/bin/loopback "$SECONDS_TO_RUN" &
pid=$!
for _ in $(seq 50); do pw-link -i | grep -q '^pwnode-test:back$' && break; sleep 0.1; done
pw-link "$SRC" pwnode-test:in
pw-link pwnode-test:out pwnode-test:back
echo "linked: $SRC -> in, out -> back"
wait $pid
echo "exit: $?"
pw-link -io | grep pwnode-test || echo "node gone"
