#!/usr/bin/env bash
# Opens the app on invented data, uses it by keyboard, and checks that every screen was drawn.
#   Scripts/ui-test.sh [new folder for the pictures]
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${1:-$(mktemp -d)}"
Scripts/screenshots.sh "$OUT" dark all
# Each line of keys.txt says what a key press should have done, and what it did.
python3 - "$OUT" <<'PY'
import os, sys
out = sys.argv[1]
keys = open(f"{out}/keys.txt").read().splitlines()
want = ["command-K opens it: true", "typing usage and Return: Usage, open false",
        "typing board, Down, Up, Return: Sessions, board true", "Escape closes it: true"]
assert keys == want, keys
names = ["Dashboard", "Activity", "Tools", "Usage", "Processes", "Alerts", "Extensions", "Board", "Hierarchy", "Menu", "Settings", "Connect", "Widget", "Risky", "Self-check"]
names += [f"Session-{t}" for t in ["Overview", "Conversation", "Prompts", "Tools", "Files", "Context", "Subagents", "Compare"]]
data = {}
for n in names:
    assert os.path.exists(f"{out}/{n}.png"), f"{n} was not drawn"
    data[n] = open(f"{out}/{n}.png", "rb").read()
    # An empty window packs down to a few thousand bytes.
    assert len(data[n]) > 12000, f"{n} looks empty"
tabs = [n for n in names if n.startswith("Session-")]
assert len({data[n] for n in tabs}) == len(tabs), "two session tabs look the same"
print(f"Keys work and {len(names)} screens were drawn.")
PY
