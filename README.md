<img src="Resources/icon.svg" width="96" alt="">

# Agent Monitor

[![CI](https://github.com/rudraleo/agent-monitor/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/rudraleo/agent-monitor/actions/workflows/test.yml)
[![Latest release](https://img.shields.io/github/v/release/rudraleo/agent-monitor?label=release)](https://github.com/rudraleo/agent-monitor/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/rudraleo/agent-monitor/total?label=downloads)](https://github.com/rudraleo/agent-monitor/releases)
[![Stars](https://img.shields.io/github/stars/rudraleo/agent-monitor?style=flat)](https://github.com/rudraleo/agent-monitor/stargazers)

[![macOS 26 or later](https://img.shields.io/badge/macOS-26%2B-black?logo=apple)](#install)
[![Apple silicon and Intel](https://img.shields.io/badge/Apple_silicon_%7C_Intel-universal-555)](#install)
[![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](Package.swift)
[![No telemetry](https://img.shields.io/badge/telemetry-none-2ea44f)](#privacy)
[![MIT license](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

A native macOS app that shows what your AI coding agents are doing: their conversations, tool calls, context, tokens,
cost, subagents, and the CPU, memory and power they use. It reads Claude Code, Codex, Grok CLI, Grok Build (formerly Cursor),
Antigravity, Gemini CLI, OpenCode, Copilot CLI, Cline and Aider.

<img src="Screenshots/dashboard-dark.png" alt="The dashboard: working sessions, tokens, CPU, memory, power, each agent, where tokens go and cost by model">

- **Live sessions:** who is working, who is waiting for you, how full each context is, and which run an older version of their agent. Pin, tag and note the ones that matter.
- **Everything an agent did:** prompts, replies, tool calls and their results, subagents and tasks, with search.
- **Cost:** tokens and list prices by model, project, branch, day, prompt, skill, MCP server and pull request, with plan and API use kept apart, budgets, and how much of a Claude plan is used.
- **Hierarchy:** sessions under the ones they were forked or moved to the background from, with their subagents, or all in one flat list.
- **Changes:** the files a session edited, what is different in them, and two sessions side by side.
- **Risky actions:** calls that deleted files, discarded git work, ran a download or opened secrets, in one list.
- **Resources:** CPU, memory and power for each agent, kept for 14 days.
- **Alerts:** an agent needs you, is stuck, repeats itself, keeps failing, does something risky or passes a limit, on your Mac or through a webhook, and a weekly summary if you want one.
- **Extensions:** the plugins, skills, MCP servers, hooks and settings of each agent, and marketplaces to add more from.
- **Widget and Shortcuts:** who is waiting, who is working and what today cost.
- **Ask:** questions answered by Apple's on-device model, on Macs with Apple Intelligence turned on.
- **Leo:** a small lion who naps when nothing is running.

Only agents found on your Mac appear. Without any, the pages and the widget say so instead of showing empty panels.

| One session | What fills its context |
| --- | --- |
| ![A session's cost, tokens, context and tools](Screenshots/session.png) | ![The parts of a session's context and how it grew](Screenshots/context.png) |
| **Cost, budgets and plan limits** | **When agents work** |
| ![What a plan covers, two budgets, how much of a Claude plan is used, what drives the cost, and the prompts, skills and MCP servers that cost the most](Screenshots/usage.png) | ![Tool calls by hour and weekday, a health score and the latest activity](Screenshots/activity.png) |
| **Which session came from which, and two side by side** | **What needs you, in the menu bar** |
| ![Sessions and subagents under the session they came from, beside a comparison of two sessions](Screenshots/hierarchy.png) | <img src="Screenshots/needs-you.png" width="280" alt="Two sessions that need an answer, each with what it asks and a Go to It button, above a budget, a plan limit and the other sessions"> |
| **What each prompt cost** | **Risky actions** |
| ![A session's prompts with when each was sent, how long it took, its calls, tokens and cost](Screenshots/prompts.png) | ![How often each tool was called, above a list of calls that deleted files or opened secrets](Screenshots/risky.png) |

The projects and figures in these pictures are invented. `Scripts/screenshots.sh` makes them without reading your agents' files.

## Privacy

There is no account, analytics or server, and what the app reads stays on your Mac by default. Data leaves it only through things you
turn on or start yourself: checking for updates, which asks GitHub for the newest version and sends nothing about you, checking the agents' versions, which asks npm about the agents you use, webhooks, marketplaces and installs, agents you run from the app, and agents you connect to its reports.
The app's database holds text from your conversations, so treat it as you would the agents' own files.

Passwords, keys and tokens in a usual form are hidden before text is saved. No list of patterns finds every secret, and the agents' own files,
copies from other computers and what you open from them are not changed.

## Install

Needs macOS 26 or later.

1. Open `Agent-Monitor-<version>.dmg` from [Releases](https://github.com/rudraleo/agent-monitor/releases) and drag Agent Monitor to Applications.
2. Open it. Releases are signed and notarized by Apple, so macOS only asks you to confirm the first time.

Or with Homebrew:

    brew tap rudraleo/agent-monitor https://github.com/rudraleo/agent-monitor
    brew install --cask rudraleo/agent-monitor/agent-monitor

Or build it yourself with Xcode 27:

    git clone https://github.com/rudraleo/agent-monitor.git
    cd agent-monitor
    Scripts/bundle.sh --install  # build, copy to /Applications and open

Closing the window leaves the app running in the menu bar, which alerts need; use Quit in the menu bar panel to stop it. To start it at login, turn on
Open at login in Settings (Command-comma). A copy you built can also update itself there when its source folder has changed;
a downloaded one is updated by replacing it with the new version, and a Homebrew one with `brew upgrade --cask agent-monitor`.

For development:

    Scripts/bundle.sh --run      # build and open "build/Agent Monitor.app"
    swift test                   # core tests
    Scripts/ui-test.sh           # opens the app on invented data and checks its keys and screens
    Scripts/smoke.sh .build/debug/agentmon   # compares the reports with plain sums
    swift run agentmon status    # check the data layer without the app
    Scripts/dmg.sh               # make the DMG for other people

Building needs Xcode 27. If `xcode-select -p` points at the command line tools, set
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.

## Layout

- `Sources/AgentMonitorCore`: agent readers, incremental indexer, SQLite store, process sampler. No UI.
- `Sources/AgentMonitor`: the SwiftUI app.
- `Sources/agentmon`: the command-line reports and the MCP server.
- `Extras/vscode`: the sidebar for VS Code.

## How it reads agents

Agent files are opened read-only and followed from a saved position. The app's own database
(`~/Library/Application Support/AgentMonitor`) keeps short previews and the position of each full record,
which is read from the agent's file when you expand it. The previews contain conversation text.

Anything too long for a preview is also saved in full, compressed, in `conversations.sqlite` in the same folder, so it can
be read after the agent deletes its file. That can include anything the agent read. Turn it off or delete the copies in
Settings (Command-comma). Search covers the previews and the saved text. In the saved text it finds whole words in the order you
type them, and the last may be unfinished. Its index is in the same file, can about double its size, and goes when you delete the copies.

Settings can also encrypt the saved full copies, with a key kept in your login Keychain. It is off to begin with. Previews of up to 1,500 characters stay
readable in `history.sqlite`, and the agents' own files are never encrypted. Searching full text gets slower, and `agentmon` and connected agents then see only shortened text.
If the key is lost, the copies can't be read and can only be deleted. While they are locked, no new ones are saved.

| Agent | Sessions, tools, tokens | Live status | Cost |
| --- | --- | --- | --- |
| Claude Code, including sessions started in Claude Desktop | Yes | Reported by the agent | Estimated from list prices |
| Grok CLI | Yes | Estimated, or reported with its hook | Recorded by the agent |
| Codex | Yes | Estimated, or reported with its hook | Estimated from OpenAI list prices |
| Antigravity | Yes | Estimated | Estimated from Gemini list prices |
| Gemini CLI | Yes | Estimated | Estimated from Gemini list prices |
| OpenCode | Yes | Estimated | Recorded by the agent, else list prices |
| Copilot CLI | Yes | Estimated | Recorded by the agent, in GitHub credits |
| Cline | Yes | Not for the VS Code extension | Recorded by the agent, else list prices |
| Aider | Yes | Estimated | Recorded by the agent |
| Grok Build | Conversations and tool calls, without tokens or tool results | Estimated | No |
| Claude Desktop, Grok Bot | Processes only | No | No |

Claude Desktop and Grok Bot keep no conversation files that can be read; what is on the Mac is a browser cache beside their sign-in data, which the app leaves alone.
Grok Build does not record how a tool call ended, and neither does Cline, so their calls never count as failed. Gemini CLI does not record how long one took.

### When an agent changes its format

These files are not a fixed interface, and an agent can change them in any update. Unknown fields and records are skipped, but a renamed one leaves a figure missing.
The app shows a notice on every page when an agent's recent records give nothing at all, have no complete token counts, or have tool calls that never get a result.
It takes some activity to be sure, so a short session won't show one, and a smaller change can go unnoticed. Copilot CLI and Aider are not checked for token counts, and
Grok Build has none. **Report** opens a GitHub issue with the agent, both versions and what is missing, which you can read before you submit it.

## Extensions

The Extensions page lists the plugins, mods, skills, MCP servers, hooks, subagents, commands and settings of each agent.

| Agent | Turn on or off | Add and remove | How |
| --- | --- | --- | --- |
| Claude Code | plugins, mods, skills | plugins, skills, MCP servers | `claude plugin`, `claude mcp`, `skillOverrides` in `~/.claude/settings.json` |
| Claude Desktop | in Claude | MCP servers | `claude_desktop_config.json` |
| Grok Build (formerly Cursor) | in Grok Build | plugins, skills, MCP servers | `~/.cursor/plugins/local`, `~/.cursor/mcp.json` |
| Grok CLI | plugins, MCP servers | plugins, skills, MCP servers | `grok plugin`, `grok mcp` |
| Antigravity | plugins, MCP servers | plugins, skills, MCP servers | `agy plugin`, `agy mcp` |

- **Marketplaces:** add `owner/repo` or a git address to see its plugins and what each contains. Only the file list and a few manifests are read, and nothing is installed until you choose agents for it.
- **Safety:** variables, headers and anything that looks like a key are hidden. Files edited directly are first copied to `~/Library/Application Support/AgentMonitor/backups`, readable only by you. Removed skills go to the Trash.
- **Editing:** instructions, memory, your own skills, subagents and commands, and keyboard shortcuts open in an editor. A save is refused if the file changed in the meantime. Projects in Desktop, Documents, Downloads and similar guarded folders are not searched.
- **Settings:** choose Settings for Claude Code to change those with a fixed set of values. One bad value makes Claude Code ignore the whole file, so others are only shown, and permission settings are left out on purpose.
- **Limits:** hooks are shown, not edited, and so are other agents' settings. A marketplace command that needs approval must be approved in Claude Code itself.

Set `AGENTMON_LIVE=1` when running `swift test` to also install and remove a real plugin in a temporary home folder.

## Alerts

Needs you, high CPU, high memory, context nearly full and daily cost. Limits are on the Alerts page.
Context is measured against the size where the agent usually compacts, which can be far below the model's window.

### Needs you

Settings > Connect turns this on for each agent by adding a hook to the agent's own settings, after a backup. `agentmon hooks` does the same.

| Agent | Tells the app | File |
| --- | --- | --- |
| Claude Code | when it waits for an answer | `~/.claude/settings.json` |
| Grok CLI | that, and when a turn starts and ends | `~/.grok/hooks/agent-monitor.json` |
| Codex | that, and when a turn starts and ends | `~/.codex/hooks.json` |

With its hook on, the status of Grok CLI and Codex is reported instead of estimated. Codex skips a new hook until you approve it with `/hooks`, and
Grok runs hooks only in folders you trust. Antigravity has no event for a permission prompt. The hooks send to a socket only you can open, print nothing
and can't answer for you. Prompts and replies that come with an event are not kept.

Waiting sessions come first in the menu bar panel, with what each one asks. Control-Option-Command-N shows them from any app; change or turn it off in
Settings > General. **Go to It** brings the agent's window forward, and picks its tab in Terminal and iTerm once you allow that. In other
apps, such as IntelliJ IDEA, Herdr and Claude, it brings the app forward but can't pick the tab. The same goes for a session inside tmux. If no app can be found, it says so.

"Stuck agent" needs a status the agent reports itself, so it covers Claude Code, and Grok CLI and Codex with their hooks on. It stays quiet while anything the
agent started is using the CPU. "Repeated failures" counts tool calls and API requests that fail within 10 minutes.
"Going in circles" tells you when the same call keeps failing, or one file is edited again and again while calls fail. "Shared folder", off to begin with, tells you when two sessions work in one folder at once.
Alerts stay marked until you open them or mark them as seen; a "Needs you" alert clears once you answer.

"Risky actions", off to begin with, tells you after an agent deleted files, forced a push, threw away git work, piped a download into a shell, or opened a `.env` file,
an SSH key or a similar secret. **Tools > Risky actions** lists them all. Calls are recognised by their shape: a command that is only mentioned in a string or a file is left out,
and so is deleting build folders and temporary files. It can still miss some, and it stops nothing. "Weekly summary", also off, tells you once a week what the last one cost,
next to the week before.

### Webhooks

The Alerts page can also send alerts to Slack, Discord, Microsoft Teams, ntfy or any address that accepts JSON. Nothing is
sent until you add one. Create an incoming webhook at the service, paste its address and use Send Test.

- **What is sent:** the kind of alert, the agent's name and the figures behind it. Never prompts, replies or commands. Session names are often the first words of a prompt, so they are sent only if you turn that on. The same goes for project names in a weekly summary.
- **The address:** kept in your login Keychain, because anyone who has it can post there. It is saved through Apple's `security` tool, so other programs running as you could read it too.
- **Failures:** a message is tried three times over about 35 seconds, then the Alerts page shows why it was not sent. Redirects are not followed.
- **Other services** receive `event`, `title`, `message`, `text`, `time` and, when known, `agent`.

### More rules

"Waiting for you" and "Many tokens" are off until you turn them on. Both are told once: for each time a session stops, and for each session.
**Deliveries** on the Alerts page lists every webhook message. A webhook to your own service can sign its messages: `X-Agent-Monitor-Signature` is
`sha256=` and the HMAC-SHA256, with the webhook's key, of `X-Agent-Monitor-Timestamp`, a full stop and the body. Refuse old timestamps.

## Asking from an agent or the command line

`agentmon` is inside the app, in `Contents/MacOS`. Try `agentmon sessions --sort cost`, `agentmon usage --by day` or `agentmon search "text"`; `--json` and `--csv` are for scripts.
`agentmon mcp` is a read-only MCP server with the same reports. Settings > Connect adds it to an agent. Session names and conversations are left out unless you
include them (`--with-text`), because what an agent reads goes to its AI provider. If you move the app, add it again.

`Scripts/vscode.sh` packs a sidebar for VS Code and editors built on it as `build/agent-monitor.vsix`.

## Running Claude Code in the app

**Run Here** in Start an Agent, and **Resume Here** on an ended session, open a window instead of the terminal. Claude Code asks this app before it does
anything its permission mode does not already allow; each question is answered once, and there is no "always". It does not ask whether you trust the folder.
Closing the window ends the conversation, which can be resumed.

## Other computers

Settings > Computers copies Claude Code, Grok CLI, Codex, Antigravity, Grok Build, Gemini CLI and Copilot CLI conversations from another computer with `rsync` over SSH, every three minutes. Only conversation files
are copied, whole, into `~/Library/Application Support/AgentMonitor/machines`. It needs an SSH key that works without a password, and one earlier `ssh` connection.
Status is estimated and there is no CPU, memory or "needs you" for them.

## Finding your way

Point at any chart to read its exact figures. The range buttons on the Dashboard change every chart there except the agent tiles, which always show the last
five minutes. CPU, memory and power readings are kept for 14 days, so longer ranges show those. Settings > General switches between light, dark and the Mac's own setting.

Leo, the lion in the corner, naps when nothing runs and tells you when something needs you. Command-B talks to it; right-click moves or hides it.
Sounds are in Settings, and off to begin with.

**Activity** has a map of the hours agents work and a health score. The score is the plain average of the parts listed under it.
**Tools** can show what agents call just before and after a tool. **Usage** can be saved as a CSV or JSON file; so can the session list. By branch, a whole session counts for
the branch it was last on, and by project for the folder it began in. A session's **Overview** shows its task list, and
**Subagents** shows a timeline of who ran when. **Files** lists what it edited with its own tools and, while it is open, what git sees as changed; the difference is against
the last commit before the session, so it includes your own changes. **Compare** puts two sessions side by side. **Stop** interrupts an agent on this Mac, after asking you.

The desktop widget shows what the app last wrote, so the app must be running. The Shortcuts actions are Get Agents Waiting for Me, Count Working Agents and Get Agent Cost Today.

**Usage** also shows the prompts that cost the most, and what the requests cost that Claude Code marks with a skill or an MCP server. A session's **Prompts** tab has all of its prompts.
Each prompt carries everything up to the next one, so subagents and waiting for a permission are part of it. When Claude Code opened pull requests in a session, its **Overview** links to them,
each with the cost of the work since the one before. Later work can't be told apart, so it has a line of its own.

Each session shows its agent, with the icon of the agent's app if that is on this Mac, and its version. When this Mac knows of a newer one, because it is installed or another session
ran it, the session says so. An open session keeps the version it was started with, so close and resume it to change. Settings > General can also ask npm once a day for the newest version of the agents you use. That is off to begin with. Claude Code's stable channel is followed if its settings choose it. Antigravity and Grok CLI sessions have no version the app can read.

Pin a session to keep it at the top, and give it tags or a note with the button beside its title. Search finds both. Settings > General deletes sessions not used since a date you choose; pinned
and open ones stay, and so do the agents' own files. Settings > Self-Check shows which agents were found and whether everything works, as text you can put in a bug report; `agentmon check` prints it.

Command-N starts Claude Code, Codex, Grok CLI or Antigravity in a folder, and an ended session has a Resume button. Both open the
app that handles `.command` files, normally Terminal, and the agent asks for permission there as usual.

Command-K goes to any page, session, agent setup or marketplace, or passes what you typed to Ask. Command-J opens Ask.
The Sessions page can show a board with a column for each status.

## Cost and billing

Agents do not record who pays for a request. For each running Claude Code session the app checks which sign-in variables
exist (names only, never values), the Claude Code settings files, and the plan type in `~/.claude.json`, then saves
"plan" or "API". Claude usage from before that was saved is assumed to be on the current plan and shown as assumed.
Amounts are list-price estimates, unless the agent records its own, as Grok does. Settings > Prices changes what a model costs, past requests included.
Gemini has published prices; cache writes, charged from 12 January 2027, are not recorded by Antigravity. Extra usage beyond a plan cannot be told apart.
Claude Code does not log every request it makes for itself, such as the ones behind page fetches. When a session closes it saves its own total, and the app adds what
the log left out, on the day it closed. Until then, and for forked sessions, the amount shown can be a little low.
OpenAI's prices are for its Standard tier. A model it does not list, such as an older Codex one, has no price until you add it. Codex sessions that report ChatGPT plan limits count as covered by the plan.
**What drives your cost** on the Usage page shows how much went to long conversations, coming back after a break, subagents and Claude Code's own requests, with a tip for each. `agentmon drivers` prints the same.

**Budgets** on the Usage page are for a day, week or month, for everything or one agent, and count list prices. The forecast continues the pace of the last seven days. With plan usage left out, budgets and the daily cost alert still count agents that do not say who pays.
**Plan limits** are what Claude Code reports to its status line. Turning them on adds a small command to that setting, after a backup, and keeps the status line you had.

## Colours

All chart colours are in `Sources/AgentMonitor/Palette.swift`, with separate light and dark steps. The order matters:
it keeps neighbouring colours apart for colour-blind readers. Each model keeps its colour on every page.

## Brand

The icon is drawn in `Resources/icon.svg`. After changing it, run `Scripts/make-icon.sh`.

The About window, Settings and `agentmon check` say which commit a copy was built from. One that was not built from its version's
tag is marked as a development build, and a `+` after the commit means that files were changed since.

## Releasing

1. Raise `CFBundleShortVersionString` and `CFBundleVersion` in `Resources/Info.plist` and commit.
2. Push a matching tag: `git tag v0.1.0 && git push origin v0.1.0`. GitHub runs the tests, builds the DMG and puts it in a draft release.
3. Check the draft and publish it.
4. Put the new version and the checksum from the published `.sha256` file in `Casks/agent-monitor.rb`, and push it to `main`.

That DMG is not notarized, so macOS blocks it the first time someone opens it. With an Apple Developer Program membership, add these
secrets under Settings > Secrets and variables > Actions, and GitHub signs and notarizes it:

| Secret | What it is |
| --- | --- |
| `SIGN_IDENTITY` | The certificate's name, `Developer ID Application: … (TEAMID)` |
| `SIGN_CERTIFICATE` | The certificate and its key, exported from Keychain Access as a `.p12`, then `base64 -i file.p12` |
| `SIGN_CERTIFICATE_PASSWORD` | The password chosen for that export |
| `NOTARY_APPLE_ID`, `NOTARY_TEAM_ID`, `NOTARY_PASSWORD` | The Apple account, its team ID and an app-specific password |

Or make a notarized one on your Mac and put it in the draft:

    SIGN_IDENTITY="Developer ID Application: …" NOTARY_PROFILE=name Scripts/dmg.sh

## Contributing

Issues and pull requests are welcome. Agent files often hold private conversations, so make up the data in tests and bug
reports instead of pasting your own. Before a pull request:

    Scripts/format.sh            # puts the code in the project's style, set in .swift-format, and checks it
    swift test

- A function or view that does several things is split into named parts, and one that is needed twice is written once.
- A comment says why something is done, or what is not plain from the code.
- A fix comes with a test that fails without it.
- A figure on screen says what it is made of, and an estimate says that it is one.

## License

MIT, see `LICENSE`. Code from other projects is listed in `THIRD_PARTY.md`. Not affiliated with Anthropic, xAI, Google or OpenAI.
