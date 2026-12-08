#!/bin/bash
# Live end-to-end check of action cues against Tests/actions-page.html.
#
#   Tests/actions-live-test.sh [runs]        default 1 run
#
# THIS TAKES OVER THE POINTER AND KEYBOARD for about 25 seconds per run: keep your hands off.
# It opens the test page in the default browser (which must be Google Chrome, with
# View > Developer > Allow JavaScript from Apple Events switched on), runs every cue in
# Tests/actions-demo.md for real, and compares the page's title with the expected one.
# Needs Accessibility for whatever launches it (the terminal, here) and a built app (./build.sh).
set -uo pipefail
cd "$(dirname "$0")/.."
BIN="$PWD/build/Script Reader.app/Contents/MacOS/ScriptReader"
[ -x "$BIN" ] || { echo "build the app first: ./build.sh"; exit 1; }
RUNS="${1:-1}"
EXPECTED="$(sed -n 's/^<!-- expected title: \(.*\) -->$/\1/p' Tests/actions-demo.md | head -1)"
LOG="$(mktemp -t scriptreader-actions).log"

python3 -m http.server 8377 --bind 127.0.0.1 --directory Tests >/dev/null 2>&1 &
SERVER=$!
trap 'kill $SERVER 2>/dev/null' EXIT
sleep 1

passed=0
for run in $(seq 1 "$RUNS"); do
    : > "$LOG"
    "$BIN" --script Tests/actions-demo.md --actions live --fire-all 1 --expect-title "$EXPECTED" \
        --no-studio --log "$LOG" --exit-after 120 "${@:2}"
    status=$?
    if [ $status -eq 0 ] && grep -q "  PASS" "$LOG"; then
        passed=$((passed + 1))
        echo "run $run: PASS"
    else
        echo "run $run: FAIL (exit $status)"
        grep -E "FAILED|FAIL |TITLE|refused|DISARMED" "$LOG" | cut -c1-200
        cp "$LOG" "$LOG.run$run"; echo "  full log kept: $LOG.run$run"
    fi
done
echo "$passed of $RUNS passed  (log: $LOG)"
[ "$passed" -eq "$RUNS" ]
