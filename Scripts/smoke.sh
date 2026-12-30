#!/usr/bin/env bash
# Runs a built agentmon over invented history and compares what it reports with plain sums. Nothing of yours is read.
#   Scripts/smoke.sh <path to agentmon>
set -euo pipefail
cd "$(dirname "$0")/.."
TOOL="${1:?Give the path to agentmon}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/home"
export AGENTMON_DB="$WORK/history.sqlite" AGENTMON_HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home"
"$TOOL" status > /dev/null
python3 Scripts/demo-data.py "$WORK/home" "$AGENTMON_DB" "$WORK/processes.json"
report() { "$TOOL" "$@" --days 3650 --limit 1000 --json; }
report overview > "$WORK/overview.json"
report usage --by model > "$WORK/usage.json"
report tools > "$WORK/tools.json"
python3 - "$WORK" <<'PY'
import json, sqlite3, sys
w = sys.argv[1]
load = lambda n: json.load(open(f"{w}/{n}.json"))
db = sqlite3.connect(f"{w}/history.sqlite")
one = lambda q: db.execute(q).fetchone()[0]
o, usage, tools = load("overview")[0], load("usage"), load("tools")
cost, requests = one("SELECT SUM(cost) FROM usage"), one("SELECT COUNT(*) FROM usage WHERE agent != 'unlogged'")
calls = one("SELECT COUNT(*) FROM events WHERE kind = 'tool' AND copied = 0")
assert requests > 100 and calls > 100, "the invented history is empty"
for name, got, want in [
    ("cost", o["cost_usd"], cost), ("cost by model", sum(r["cost_usd"] or 0 for r in usage), cost),
    ("requests", sum(r["requests"] for r in usage), requests),
    ("calls", o["tool_calls"], calls), ("calls by tool", sum(r["calls"] for r in tools), calls),
]:
    print(f"{name}: {got} (sum {want})")
    assert abs(got - want) < 0.01, name
PY
echo "The reports add up."
