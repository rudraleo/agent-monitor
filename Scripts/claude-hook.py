#!/usr/bin/env python3
"""Add or remove Agent Monitor's one hook in Claude Code's settings.

    claude-hook.py install | remove [settings.json]

Backs the file up first, leaves every other entry as it is, and is safe to run twice.
"""
import json, os, shutil, sys, tempfile, time

COMMAND = ('/usr/bin/nc -U -w 2 "$HOME/Library/Application Support/AgentMonitor/hooks.sock"'
           ' >/dev/null 2>&1 || true')
ENTRY = {
    "matcher": "permission_prompt|elicitation_dialog|elicitation_url_dialog|agent_needs_input",
    "hooks": [{"type": "command", "command": COMMAND, "async": True, "timeout": 5}],
}
MARK = "AgentMonitor/hooks.sock"


def main():
    if len(sys.argv) not in (2, 3) or sys.argv[1] not in ("install", "remove"):
        sys.exit(__doc__)
    root = os.environ.get("CLAUDE_CONFIG_DIR", os.path.expanduser("~/.claude"))
    path = os.path.realpath(sys.argv[2] if len(sys.argv) == 3 else os.path.join(root, "settings.json"))
    text = open(path, encoding="utf-8").read() if os.path.exists(path) else "{}"
    settings = json.loads(text)  # stops here, changing nothing, if the file is not valid JSON
    before = json.dumps(settings)

    hooks = settings.setdefault("hooks", {})
    groups = [g for g in hooks.get("Notification", [])
              if not any(MARK in h.get("command", "") for h in g.get("hooks", []))]
    if sys.argv[1] == "install":
        groups.append(ENTRY)
    if groups:
        hooks["Notification"] = groups
    else:
        hooks.pop("Notification", None)
    if not hooks:
        del settings["hooks"]
    if json.dumps(settings) == before:
        print("Already up to date, nothing changed.")
        return

    if os.path.exists(path):
        stem = backup = f"{path}.agentmonitor-{time.strftime('%Y%m%d-%H%M%S')}"
        n = 1
        while os.path.exists(backup + ".bak"):  # never overwrite an earlier backup
            n += 1
            backup = f"{stem}-{n}"
        backup += ".bak"
        shutil.copy2(path, backup)
        print("Backup:", backup)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path))
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(settings, f, indent=2, ensure_ascii=False)
        if text.endswith("\n"):
            f.write("\n")
    if os.path.exists(path):
        shutil.copymode(path, tmp)
    os.replace(tmp, path)  # atomic, so a running session never sees half a file
    print("Updated:", path)


main()
