#!/usr/bin/env python3
"""Fill an empty Agent Monitor history with invented work, for README screenshots.

    demo-data.py <home folder> <history.sqlite> <processes.json>

Everything is made up; nothing is read from this Mac. Scripts/screenshots.sh runs it.
"""
import json, math, os, random, sqlite3, subprocess, sys, time

home, database, processes = sys.argv[1:]
random.seed(7)
now, day = time.time(), 86400
db = sqlite3.connect(database)
for table in ("sessions", "agents", "events", "usage", "samples", "alerts", "billing"):
    if db.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0]:
        sys.exit(f"{database} already has history, so it is left alone.")

# USD per million tokens: input, cache write, cache read, output. Grok records its own cost, so its rate is a stand-in.
RATES = {"claude-opus-5-6": (4, 5, .2, 20), "claude-sonnet-5-6": (2, 2.5, .1, 10), "claude-haiku-5-5": (.1, .125, .01, .5),
         "gemini-4-neon-high": (3, 3, .15, 15), "grok-4.7-build": (2, 2, .2, 10)}
PROJECTS = {
    "recipe-box": ["Add a shopping list to each recipe", "Import recipes from a photo", "Fix fractions in ingredient amounts", "Speed up recipe search"],
    "weather-map": ["Draw rain radar over the map", "Cache map tiles for offline use", "Show wind as arrows", "Find why the forecast is an hour late"],
    "trail-log": ["Record a hike in the background", "Export a trail as GPX", "Smooth the elevation chart", "Write tests for distance totals"],
    "pixel-garden": ["Let plants grow while the game is closed", "Add a watering can", "Fix the save file on first launch"],
}
FILES = ["src/search.ts", "src/list/ShoppingList.tsx", "src/units.ts", "tests/units.test.ts", "README.md", "src/api/client.ts", "package.json"]
CALLS = [("Read", lambda: random.choice(FILES)), ("Bash", lambda: random.choice(["npm test", "npm run lint", "git diff --stat", "npm run build", "git status"])),
         ("Edit", lambda: random.choice(FILES)), ("Grep", lambda: random.choice(["formatAmount", "useRecipes", "TODO", "parseUnit"])),
         ("Write", lambda: random.choice(FILES)), ("WebFetch", lambda: "https://example.com/docs/units"), ("mcp__maps__search_tiles", lambda: "zoom 12, 8 tiles")]
WEIGHTS = [30, 34, 18, 10, 5, 2, 3]
REPLIES = ["The amounts now round to the nearest quarter.", "All 42 tests pass.", "I found it: the unit was read before it was trimmed.",
           "The list groups items by aisle, and ticked items move to the bottom.", "I'll check how the search index is built first."]
FOLLOW_UPS = ["Run the tests and fix what fails", "Use the same layout as the search page", "Now do it for the other screens", "Why did you change the client?", "Write a test for this", "Open a pull request"]
RISKY = [("rm -rf src/legacy", "deletes"), ("git push --force origin main", "history"), ("cat .env", "secrets")]
message = 0


def session(client, model, project, title, start, length, turns, context, window, mode="", agents=0, version="2.1.358"):
    """One session and everything in it. Returns its native id."""
    global message
    native = "%08x-0000-4000-8000-%012x" % (random.getrandbits(32), random.getrandbits(48))
    sid, end = f"{client}:{native}", start + length
    ledger = {"systemChars": 14000, "tools": {"Bash": 9000, "Read": 5200, "Edit": 4100, "Agent": 7000, "mcp__maps__search_tiles": 3600},
              "messages": {"Tool results": int(context * 2.1), "Agent replies": int(context * .4), "Tool calls": int(context * .5),
                           "Your prompts": 9000, "Thinking": int(context * .3)}, "carried": 0, "lastCompactionAt": 0}
    db.execute("INSERT INTO sessions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,'')",
               (sid, client, native, title, f"{home}/Projects/{project}", model, "main", version, "cli", mode, "medium" if client == "claudeCode" else "",
                start, end, context, window, 0, json.dumps(ledger).encode()))
    workers = [("", start, end)]
    for i in range(agents):
        a, b = start + length * (.1 + .12 * i), start + length * (.35 + .13 * i)
        kind, what = [("Explore", "Find where amounts are parsed"), ("general-purpose", "Write tests for unit conversion"), ("Explore", "Check how other screens show lists"),
                      ("general-purpose", "Review the change")][i % 4]
        db.execute("INSERT INTO agents VALUES (?,?,?,?,?,?,?)", (sid, f"a{i}", kind, what, "claude-haiku-5-5", a, b))
        workers.append((f"a{i}", a, b))

    def event(agent, ts, kind, title, preview="", tool="", status="", ms=None, result=""):
        global message
        message += 1
        db.execute("INSERT INTO events(session,agent,ts,kind,tool,call_id,title,preview,result,status,decision,duration_ms,path,off,len,kept)"
                   " VALUES (?,?,?,?,?,?,?,?,?,?,?,?,'',0,0,1)",
                   (sid, agent, ts, kind, tool, f"c{message}" if tool else None, title, preview or title, result, status, "accept by rule" if tool else "", ms))

    event("", start, "prompt", title)
    for i, text in enumerate(random.sample(FOLLOW_UPS, 3)):
        event("", start + length * (.3 + .2 * i), "prompt", text)
    if client == "claudeCode" and random.random() < .4:
        number, opened = random.randint(20, 90), start + length * .8
        db.execute("INSERT INTO pulls VALUES (?,?,?,?,'')", (sid, f"https://github.com/example/{project}/pull/{number}", f"example/{project} #{number}", opened))
    for agent, a, b in workers:
        n = turns if not agent else max(3, turns // 6)
        used = "claude-haiku-5-5" if agent else model
        for t in range(n):
            ts = a + (b - a) * (t + 1) / n
            size = int((context if not agent else 40000) * (.25 + .75 * (t + 1) / n))
            write, out = random.randint(900, 5200), random.randint(250, 1900)
            cost = None
            if used in RATES:
                i, w, r, o = RATES[used]
                cost = (300 * i + write * w + size * r + out * o) / 1e6
            message += 1
            db.execute("INSERT INTO usage(client, msg_id, session, agent, path, ts, model, input, cache_write, cache_read, output, thinking, cost, listed) VALUES (?,?,?,?,'',?,?,?,?,?,?,?,?,?)", (client, f"m{message}", sid, agent, ts, used, 300, write, size, out, out // 3, cost, cost))
            tool, words = random.choices(CALLS, WEIGHTS)[0]
            text, bad = words(), random.random() < .03
            event(agent, ts - 1.5, "tool", text, text, tool, "error" if bad else "ok", random.randint(30, 4200), "1 test failed" if bad else "Done")
            if t % 6 == 5 and not agent:
                event("", ts, "reply", random.choice(REPLIES))
    if random.random() < .15:
        command, risk = random.choice(RISKY)
        event("", start + length / 2, "tool", command, command, "Bash", "ok", 900, "Done")
        db.execute("UPDATE events SET risk = ?, risk_what = ? WHERE id = last_insert_rowid()", (risk, command))
    if client == "claudeCode":
        db.execute("UPDATE usage SET server = 'maps' WHERE session = ? AND rowid % 12 = 0", (sid,))
        db.execute("UPDATE usage SET skill = 'review' WHERE session = ? AND rowid % 15 = 0", (sid,))
        db.execute("INSERT INTO billing VALUES (?,?,'subscription')", (sid, start))
    return native


# A month of finished work, less of it at weekends.
for back in range(29, 0, -1):
    midnight = now - now % day - back * day
    busy = .4 if time.localtime(midnight).tm_wday >= 5 else 1
    for _ in range(max(1, round(random.uniform(2, 5) * busy))):
        project = random.choice(list(PROJECTS))
        client, model, window, version = random.choices(
            [("claudeCode", "claude-opus-5-6", 1000000, "2.1.358"), ("claudeCode", "claude-sonnet-5-6", 1000000, "2.1.351"), ("antigravity", "gemini-4-neon-high", 0, ""),
             ("grokCLI", "grok-4.7-build", 256000, "")], [55, 22, 12, 11])[0]
        session(client, model, project, random.choice(PROJECTS[project]), midnight + random.uniform(14, 22) * 3600, random.uniform(1500, 9000),
                random.randint(50, 230), random.randint(60000, 190000), window, agents=random.choice([0, 0, 1, 2]) if client == "claudeCode" else 0, version=version)

# Today's open sessions, tied to invented processes. Process numbers this high never exist on a Mac.
os.makedirs(f"{home}/.claude/sessions")
running, pid = [], 990000


def process(client, name, role, cwd, cpu, mb, watts, root=None):
    global pid
    pid += 1
    running.append(dict(pid=pid, root=root or pid, name=name, role=role, client=client, cwd=cwd, started=now - 9000, cpu=cpu, memory=mb << 20, watts=watts, threads=14))
    return pid


# The second goes on in the background from the first.
OPEN = [("claudeCode", "claude-opus-5-6", "recipe-box", "Add a shopping list to each recipe", 2400, 40, 143000, 1000000, 1, "idle", 0),
        ("claudeCode", "claude-opus-5-6", "recipe-box", "Add a shopping list to each recipe", 5400, 160, 412000, 1000000, 4, "busy", 38),
        ("claudeCode", "claude-sonnet-5-6", "weather-map", "Draw rain radar over the map", 3000, 90, 186000, 1000000, 1, "busy", 21),
        ("claudeCode", "claude-opus-5-6", "trail-log", "Smooth the elevation chart", 4200, 110, 248000, 1000000, 2, "idle", 1),
        ("grokCLI", "grok-4.7-build", "pixel-garden", "Add a watering can", 2600, 60, 91000, 256000, 0, "", 4)]
for i, (client, model, project, title, length, turns, context, window, agents, status, cpu) in enumerate(OPEN):
    quiet = 5 if status == "busy" else 5500 if i == 0 else 400
    job = [{"parkedJobId": "demo"}, {"kind": "bg", "jobId": "demo"}][i] if i < 2 else {}
    native = session(client, model, project, title, now - length - quiet, length, turns, context, window, "auto" if client == "claudeCode" else "", agents,
                     version="" if client != "claudeCode" else "2.1.351" if project == "trail-log" else "2.1.358")
    folder = f"{home}/Projects/{project}"
    root = process(client, "claude" if client == "claudeCode" else "grok", "Agent", folder, cpu, random.randint(380, 620), cpu * .011)
    if status == "busy":
        process(client, "node", "Tool", folder, cpu * .6, 240, cpu * .006, root)
    if status:
        with open(f"{home}/.claude/sessions/{root}.json", "w") as f:
            json.dump({"pid": root, "sessionId": native, "status": status, "startedAt": int((now - 8999) * 1000), **job}, f)
for client, name, cpu, mb in (("claudeDesktop", "Claude", 3, 690), ("antigravity", "Antigravity", 5, 820)):
    process(client, name, "App", "", cpu, mb, cpu * .01)
with open(processes, "w") as f:
    json.dump(running, f)
with open(f"{home}/.claude.json", "w") as f:
    json.dump({"oauthAccount": {"organizationType": "claude_max", "subscriptionCreatedAt": time.strftime("%Y-%m-%dT00:00:00Z", time.gmtime(now - 200 * day))}}, f)

# Readings: every ten seconds for the last hour, every ten minutes for two weeks.
base = {}
for p in running:
    c = base.setdefault("client:" + p["client"], [0, 0, 0])
    for i, v in enumerate((p["cpu"], p["memory"], p["watts"])):
        c[i] += v
times = [now - 14 * day + i * 600 for i in range(int(14 * day / 600) - 6)] + [now - 3600 + i * 10 for i in range(360)]
for ts in times:
    hour = time.localtime(ts).tm_hour
    awake = 1 if ts > now - 7200 else .9 if 9 <= hour <= 19 else .12
    total = [0, 0, 0]
    for n, (key, (cpu, memory, watts)) in enumerate(base.items()):
        wave = awake * (1 + .35 * math.sin(ts / 130 + n * 2) + random.uniform(-.2, .25))
        row = (cpu * wave, memory * (.75 + .25 * awake + .02 * math.sin(ts / 900 + n)), watts * wave)
        db.execute("INSERT INTO samples VALUES (?,?,?,?,?)", (key, ts, *row))
        total = [a + b for a, b in zip(total, row)]
    db.execute("INSERT INTO samples VALUES ('all',?,?,?,?)", (ts, *total))
for hours, kind, title, body in ((3, "failures", "Fix fractions in ingredient amounts", "5 tool calls failed in 10 minutes"), (26, "needsYou", "Export a trail as GPX", "Claude needs your permission to use Bash")):
    db.execute("INSERT INTO alerts(ts,kind,key,session,title,body,seen) VALUES (?,?,'demo',NULL,?,?,1)", (now - hours * 3600, kind, title, body))
newest = [r[0] for r in db.execute("SELECT id FROM sessions ORDER BY last DESC LIMIT 4")]
db.execute("INSERT INTO marks VALUES (?,1,'release,ui','Check the amounts in cups before merging.')", (newest[1],))
db.execute("INSERT INTO marks VALUES (?,0,'later','')", (newest[3],))
db.commit()
print(f"{db.execute('SELECT COUNT(*) FROM sessions').fetchone()[0]} invented sessions")

# One project is real, so that a session has a difference to show.
folder = f"{home}/Projects/recipe-box"
os.makedirs(folder + "/src/list")


def write(name, text):
    with open(f"{folder}/{name}", "w") as f:
        f.write(text)


write("src/units.ts", """export function formatAmount(value: number, unit: string) {
  return value.toFixed(2) + unit;
}

export const units = ["g", "kg", "ml", "l", "cup"];
""")
write("README.md", "# Recipe box\n")
stamp = f"{int(now - 30 * day)} +0000"
env = {"PATH": os.environ["PATH"], "HOME": home, "GIT_AUTHOR_DATE": stamp, "GIT_COMMITTER_DATE": stamp}
for args in (["init", "-q", "-b", "main"], ["add", "."], ["-c", "user.name=Demo", "-c", "user.email=demo@example.com", "commit", "-qm", "Start"]):
    subprocess.run(["git", "-C", folder, *args], env=env, check=True)
write("src/units.ts", """export function formatAmount(value: number, unit: string) {
  const name = unit.trim();
  const quarter = Math.round(value * 4) / 4;
  return `${quarter} ${name}`;
}

export const units = ["g", "kg", "ml", "l", "cup", "tbsp", "tsp"];
""")
write("src/list/ShoppingList.tsx", "export const ShoppingList = () => null;\n")
