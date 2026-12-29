#!/usr/bin/env bash
# Runs the tests. If they hang, shows what each thread is doing and fails, instead of waiting for the job to be stopped.
#   Scripts/ci-test.sh [seconds to wait once built]
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --build-tests
LOG="$(mktemp)"
# Through a terminal of its own, so that each line is written at once and none is lost.
script -q "$LOG" swift test --skip-build > /dev/null < /dev/null &
RUN=$!
for ((i = 0; i < ${1:-240}; i++)); do
  if ! kill -0 "$RUN" 2> /dev/null; then
    CODE=0; wait "$RUN" || CODE=$?
    cat "$LOG"; exit "$CODE"
  fi
  sleep 1
done
echo "The tests hang. Finished so far:"; cat "$LOG"
echo "Running now:"; ps -Ao pid,ppid,etime,command | grep -vE "/System|/usr/(sbin|libexec)" | cut -c1-200
for p in $(pgrep -f "swiftpm-testing-helper|swiftpm-xctest-helper"); do sample "$p" 2 -file /dev/stdout 2> /dev/null | sed -n '/Call graph/,/Total number/p'; done
kill "$RUN" 2> /dev/null || true
exit 1
