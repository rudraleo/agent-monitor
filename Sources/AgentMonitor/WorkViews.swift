import AgentMonitorCore
import SwiftUI

/// The prompts that cost the most, across sessions.
struct PromptsPanel: View {
    @Environment(Navigation.self) private var nav
    let prompts: [PromptCost]
    var body: some View {
        Panel("Prompts that cost the most", symbol: "text.bubble") {
            ExportButton(report: "prompts") { ["days": 3650] }
        } content: {
            ForEach(prompts) { p in
                Button {
                    nav.open(session: p.session)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(p.text).font(.callout).lineLimit(1)
                            Text(
                                "\(p.text == p.sessionTitle ? p.client.name : p.sessionTitle) · \(Format.ms(p.seconds * 1000)) · \(Format.calls(p.calls))"
                            ).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        Text(Format.cost(p.cost)).font(.callout.monospacedDigit())
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(p.text)
            }
        }
    }
}

/// What Claude Code marks as made for a skill or an MCP server.
struct AddonsPanel: View {
    let addons: [AddonCost]
    @State private var showsAll = false
    var body: some View {
        Panel("Skills and MCP servers", symbol: "puzzlepiece.extension") {
            if addons.count > 6 { Button(showsAll ? "Show Fewer" : "Show All") { showsAll.toggle() }.controlSize(.small) }
        } content: {
            ForEach(showsAll ? addons : Array(addons.prefix(6))) { a in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(a.name).font(.callout).lineLimit(1)
                        Text("\(a.kind.rawValue) · \(a.requests == 1 ? "1 request" : "\(a.requests.formatted()) requests")").font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 6)
                    Text(Format.cost(a.cost)).font(.callout.monospacedDigit())
                }
                .accessibilityElement(children: .combine)
            }
            Text("The whole cost of the requests Claude Code marks with each. One with both counts twice.").font(.caption).foregroundStyle(
                .secondary)
        }
    }
}

struct SessionPrompts: View {
    @Environment(AppModel.self) private var model
    let session: String
    @State private var prompts: [PromptCost] = []
    @State private var order = [KeyPathComparator(\PromptCost.price, order: .reverse)]
    var body: some View {
        Table(prompts.sorted(using: order), sortOrder: $order) {
            TableColumn("Prompt", value: \.text) { Text($0.text).lineLimit(2).help($0.text) }.width(min: 220)
            TableColumn("Sent", value: \.at) { Text($0.at.formatted(.dateTime.month().day().hour().minute())).foregroundStyle(.secondary) }
                .width(130)
            TableColumn("Took", value: \.seconds) { Text(Format.ms($0.seconds * 1000)).monospacedDigit() }.width(70)
            TableColumn("Calls", value: \.calls) { Text($0.calls.formatted()).monospacedDigit() }.width(50)
            TableColumn("Tokens", value: \.tokens) { Text(Format.tokens($0.tokens)).monospacedDigit() }.width(60)
            TableColumn("Cost", value: \.price) { Text(Format.cost($0.cost)).monospacedDigit() }.width(70)
        }
        .scrollContentBackground(.hidden)
        .overlay { if prompts.isEmpty { ContentUnavailableView("No prompts recorded", systemImage: "text.bubble") } }
        .safeAreaInset(edge: .bottom) {
            Text("Each prompt carries everything up to the next one: subagents, and any wait for a permission.").font(.caption)
                .foregroundStyle(.secondary).padding(.top, 6)
        }
        .task(id: model.revision) {
            let s = session
            prompts = await model.query { try $0.prompts(since: .distantPast, session: s, limit: 5000) } ?? []
        }
    }
}
extension PromptCost { fileprivate var price: Double { cost ?? 0 } }

/// Links to a session's pull requests, with what led to each.
struct PullsPanel: View {
    let pulls: [PullRequest]
    let after: Double
    var body: some View {
        Panel("Pull requests", symbol: "arrow.triangle.pull") {
            ForEach(pulls) { p in
                HStack(alignment: .firstTextBaseline) {
                    if let u = p.link { Link(p.name, destination: u).help(p.url) } else { Text(p.name) }
                    Text(p.at.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text(Format.cost(p.cost)).monospacedDigit()
                }
                .font(.callout)
            }
            if after >= 0.01 {
                HStack {
                    Text("Since the last one was opened")
                    Spacer()
                    Text(Format.cost(after)).monospacedDigit()
                }.font(.callout).foregroundStyle(.secondary)
            }
            Text("Each has the cost of this session's work since the one before it.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct RisksView: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav
    let since: Date
    @State private var risks: [RiskRow] = []
    var body: some View {
        Table(risks) {
            TableColumn("When") { Text($0.at.formatted(.dateTime.month().day().hour().minute())).foregroundStyle(.secondary) }.width(130)
            TableColumn("Risk") { Text($0.kind.label) }.width(120)
            TableColumn("What it ran or opened") {
                Text($0.what).font(.callout.monospaced()).lineLimit(1).help($0.what).textSelection(.enabled)
            }.width(min: 220)
            TableColumn("Result") { r in
                Text(r.status == "error" ? "Failed or refused" : r.status == "running" ? "No result yet" : "Done").foregroundStyle(
                    .secondary)
            }.width(110)
            TableColumn("Session") { r in Button(r.sessionTitle) { nav.open(session: r.session) }.buttonStyle(.link).lineLimit(1) }.width(
                min: 120)
        }
        .scrollContentBackground(.hidden)
        .overlay {
            if risks.isEmpty {
                ContentUnavailableView(
                    "Nothing risky found", systemImage: "checkmark.shield",
                    description: Text("No call in this range looks like one of these."))
            }
        }
        .safeAreaInset(edge: .bottom) {
            Text(
                "Found by the shape of each call: deleting, discarding git work, running a download, opening secrets. It can miss some and flag harmless ones, and it stops nothing."
            )
            .font(.caption).foregroundStyle(.secondary).padding(.top, 6)
        }
        .task(id: ReloadKey(input: since.timeIntervalSince1970.rounded(.down) / 60, revision: model.revision)) {
            let s = since
            risks = await model.query { try $0.risks(since: s) } ?? []
        }
    }
}

/// A pin, tags and a note, in the heading of a session.
struct MarkButtons: View {
    @Environment(AppModel.self) private var model
    let session: SessionRow
    @State private var open = false
    @State private var tags = ""
    @State private var note = ""
    var body: some View {
        HStack(spacing: 4) {
            Button(session.mark.pinned ? "Unpin" : "Pin", systemImage: session.mark.pinned ? "pin.fill" : "pin") {
                model.togglePin(session)
            }
            .help(session.mark.pinned ? "Unpin this session" : "Keep this session at the top of the list")
            Button("Tags and note", systemImage: session.mark.tags.isEmpty && session.mark.note.isEmpty ? "tag" : "tag.fill") {
                (tags, note) = (session.mark.tags.joined(separator: ", "), session.mark.note)
                open = true
            }
            .help("Tags and a note")
            .popover(isPresented: $open, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Tags").font(.caption).foregroundStyle(.secondary)
                    TextField("Tags", text: $tags, prompt: Text("bug, release")).textFieldStyle(.roundedBorder).labelsHidden()
                    Text("Note").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $note).font(.body).frame(height: 110).overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
                    Text("Kept on this Mac. Search finds both.").font(.caption).foregroundStyle(.tertiary)
                }
                .padding(14).frame(width: 300)
                // Closing it any way saves what was typed.
                .onDisappear {
                    var m = session.mark
                    (m.tags, m.note) = (SessionMark.tags(tags), note.trimmingCharacters(in: .whitespacesAndNewlines))
                    if m.tags != session.mark.tags || m.note != session.mark.note { model.setMark(m, session.id) }
                }
            }
        }
        .labelStyle(.iconOnly).controlSize(.small)
    }
}

struct TagRow: View {
    let tags: [String]
    var body: some View {
        HStack(spacing: 4) {
            ForEach(tags.prefix(4), id: \.self) {
                Text($0).font(.caption2).lineLimit(1).padding(.horizontal, 6).padding(.vertical, 1).background(Capsule().fill(.quaternary))
            }
            if tags.count > 4 { Text("+\(tags.count - 4)").font(.caption2).foregroundStyle(.secondary) }
        }
    }
}

/// Deletes sessions that have not been used since a date.
struct HistorySection: View {
    @Environment(AppModel.self) private var model
    @State private var before = Calendar.current.date(byAdding: .month, value: -6, to: Calendar.current.startOfDay(for: .now)) ?? .now
    /// What would go, and the date it was counted for.
    @State private var found: (sessions: Int, cost: Double, before: Date)?
    @State private var confirming = false
    @State private var bytes: Int64 = 0
    @State private var error: String?
    private var count: String { found.map { $0.sessions == 1 ? "1 session" : "\($0.sessions.formatted()) sessions" } ?? "" }
    var body: some View {
        Section("History") {
            LabeledContent("Space used") { Text(bytes, format: .byteCount(style: .file)).monospacedDigit() }
            DatePicker("Delete sessions not used since", selection: $before, in: ...Date.now, displayedComponents: .date)
            LabeledContent {
                HStack {
                    if model.isDeletingHistory { ProgressView().controlSize(.small) }
                    Button("Delete Sessions…") { confirming = true }.disabled((found?.sessions ?? 0) == 0 || model.isDeletingHistory)
                }
            } label: {
                Text(
                    found == nil ? "Counting" : found!.sessions == 0 ? "No sessions are that old" : "\(count), \(Format.cost(found!.cost))")
                Text("Pinned and open sessions stay.")
            }
            if let error { Text(error).foregroundStyle(Palette.critical) }
        }
        .task(id: ReloadKey(input: before, revision: model.revision)) {
            let (b, keep) = (before, model.openSessions)
            if found?.before != b { found = nil }
            let n = await model.query { try $0.countHistory(before: b, keep: keep) }
            guard !Task.isCancelled else { return }
            found = n.map { ($0.sessions, $0.cost, b) }
            bytes = model.store?.historyBytes ?? 0
        }
        .confirmationDialog("Delete \(count)?", isPresented: $confirming) {
            Button("Delete \(count)", role: .destructive) {
                if let found { Task { error = await model.deleteHistory(before: found.before) } }
            }
        } message: {
            Text(
                "Their events, saved conversations, tags and notes are deleted, and their cost leaves every total. This can't be undone. The agents' own files are not touched."
            )
        }
    }
}

/// Whether everything the app relies on works.
struct SelfCheckPage: View {
    @Environment(AppModel.self) private var model
    @State private var check: SelfCheck?
    @State private var copied = false
    @State private var failed = false
    var body: some View {
        Form {
            if failed {
                LabeledContent {
                    Button("Check Again") { Task { await run() } }
                } label: {
                    Text("The history could not be read")
                    Text("The database may be damaged or in use.")
                }
            } else if let check {
                Section("App") { ForEach(check.app) { row($0) } }
                Section("Agents on this Mac") {
                    if check.agents.isEmpty { Text("No agents were found.").foregroundStyle(.secondary) }
                    ForEach(check.agents) { row($0) }
                }
                Section {
                    LabeledContent {
                        Button("Check Again") { Task { await run() } }
                        Button(copied ? "Copied" : "Copy Report") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(check.report(appVersion: BuildInfo.current.label), forType: .string)
                            copied = true
                        }
                    } label: {
                        Text("For a bug report")
                        Text(
                            "What is shown here, with the versions of this app and macOS. No names, folders or conversations. Nothing is sent."
                        )
                    }
                }
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Checking").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped).fixedSize(horizontal: false, vertical: true)
        .task { await run() }
    }
    private func row(_ l: SelfCheck.Line) -> some View {
        LabeledContent {
            Label(
                l.state.rawValue,
                systemImage: l.state == .good ? "checkmark.circle.fill" : l.state == .note ? "info.circle" : "exclamationmark.triangle.fill"
            )
            .foregroundStyle(l.state == .good ? Palette.good : l.state == .note ? Color.secondary : Palette.warning)
        } label: {
            Text(l.name)
            Text(l.text)
        }
    }
    private func run() async {
        copied = false
        let (files, notices) = (model.progress.failures.count, model.allFormatNotices)
        let home = ProcessInfo.processInfo.environment["AGENTMON_HOME"]
        check = await model.query { try SelfCheck.run($0, home: home, unreadable: files, notices: notices) }
        failed = check == nil
    }
}

/// Says that a newer version is out, once it was looked for.
struct ReleaseNoticeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    let release: Release
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.tint)
            Text("Agent Monitor \(release.version) is out. You have \(AppModel.version).").font(.callout)
            Spacer()
            Button("Hide") { model.hide(release) }.buttonStyle(.borderless)
            Button("See What's New") { openURL(release.page) }
        }
        .controlSize(.small)
        .padding(10).background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
        .padding(.horizontal, 20).padding(.top, 10)
    }
}
