import AgentMonitorCore
import SwiftUI

/// The files a session changed, and what is different in them since it began.
struct SessionFiles: View {
    @Environment(AppModel.self) private var model
    let session: SessionRow
    @State private var files: [ChangedFile]?
    @State private var git: GitWork?
    @State private var looked: Look?
    @State private var selected: String?
    @State private var showsCalls = false

    var body: some View {
        Group {
            if let files, !files.isEmpty {
                VSplitView {
                    Table(files, selection: $selected) {
                        TableColumn("File") { f in
                            HStack(spacing: 6) {
                                Text(f.name)
                                Text(folder(f)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                            }
                            .help(f.path)
                        }
                        TableColumn("Changed by") { f in
                            Text(f.calls.isEmpty ? "Seen in git" : f.calls.count == 1 ? "1 edit" : "\(f.calls.count) edits")
                                .foregroundStyle(f.calls.isEmpty ? .secondary : .primary)
                        }
                        .width(110)
                        TableColumn("Last edit") { f in if let d = f.last { Text(d, format: .relative(presentation: .named)) } }.width(120)
                    }
                    .frame(minHeight: 140)
                    VStack(alignment: .leading, spacing: 8) {
                        if let f = files.first(where: { $0.id == selected }) {
                            HStack {
                                Text(f.name).font(.headline)
                                Spacer()
                                if git != nil, !f.calls.isEmpty {
                                    Picker("Show", selection: $showsCalls) {
                                        Text("Difference").tag(false)
                                        Text("Each edit").tag(true)
                                    }
                                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                                }
                                if session.machine.isEmpty {
                                    Button("Show in Finder", systemImage: "folder") {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: f.path)])
                                    }
                                    .controlSize(.small).disabled(!FileManager.default.fileExists(atPath: f.path))
                                }
                            }
                            if git == nil || showsCalls {
                                EditCalls(calls: f.calls).id(f.id)
                            } else if let git {
                                DiffView(git: git, path: f.path).id(f.id)
                            }
                        }
                        Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 8).frame(maxWidth: .infinity, minHeight: 220, alignment: .topLeading)
                }
            } else if files == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "No changed files", systemImage: "doc", description: Text("This session has not edited a file with its own tools.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: ReloadKey(input: session.id, revision: model.revision)) {
            let s = session
            let found = await model.query { try $0.changedFiles(s) } ?? []
            guard !Task.isCancelled else { return }
            // The history changes every few seconds while an agent works; asking git that often would load a large project.
            if let looked, looked.session == s.id {
                show(found + looked.fresh.filter { f in !found.contains { $0.path == f.path } })
                let wait = 15 - looked.at.timeIntervalSinceNow.magnitude
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                guard !Task.isCancelled else { return }
            }
            looked = Look(session: s.id, at: .now, fresh: looked?.session == s.id ? looked!.fresh : [])
            let (g, fresh) = await offMain { () -> (GitWork?, [ChangedFile]) in
                // A copied conversation names folders of the other computer.
                guard s.machine.isEmpty, !s.cwd.isEmpty, let g = GitWork(folder: s.cwd, since: s.started) else { return (nil, []) }
                // What git sees is only this session's doing while it is the one at work, or right after.
                return (g, s.status != .ended ? g.files(besides: found.map(\.path)).prefix(500).map { ChangedFile(path: $0) } : [])
            }
            // Kept even if a newer round has begun, which then shows it.
            guard looked?.session == s.id else { return }
            git = g
            looked?.fresh = fresh
            show(found + fresh)
        }
    }

    private struct Look {
        let session: String, at: Date
        var fresh: [ChangedFile]
    }
    private func show(_ all: [ChangedFile]) {
        files = all
        if !all.contains(where: { $0.id == selected }) { selected = all.first?.id }
    }

    private var note: String {
        guard session.machine.isEmpty else { return "This session ran on another computer, so only its own edits can be shown." }
        guard git != nil else {
            return "The folder is not in a git project, or git is not installed, so only the agent's own edits can be shown."
        }
        return
            "The difference is from the last commit before this session to the file as it is now, so it includes changes made by you or other agents. Files an agent changed with a command appear only while its session is open."
    }
    private func folder(_ f: ChangedFile) -> String {
        let d = (f.path as NSString).deletingLastPathComponent
        return d == session.cwd
            ? "" : d.hasPrefix(session.cwd + "/") ? String(d.dropFirst(session.cwd.count + 1)) : (d as NSString).abbreviatingWithTildeInPath
    }
}

private struct DiffView: View {
    @Environment(AppModel.self) private var model
    let git: GitWork
    let path: String
    @State private var lines: [Substring]?
    @State private var compared = Date.distantPast

    var body: some View {
        Group {
            if let lines, !lines.isEmpty {
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                            Text(l.isEmpty ? " " : String(l.prefix(1000))).font(.caption.monospaced()).textSelection(.enabled)
                                .foregroundStyle(l.hasPrefix("@@") ? .secondary : .primary)
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    l.hasPrefix("+")
                                        ? Palette.good.opacity(0.16) : l.hasPrefix("-") ? Palette.critical.opacity(0.14) : .clear)
                        }
                    }
                }
                .background(.quaternary.opacity(0.3), in: .rect(cornerRadius: 8))
            } else {
                Text(lines == nil ? "Comparing…" : "No difference since the session started. The change may have been undone.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: model.revision) {
            let wait = 5 + compared.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard !Task.isCancelled else { return }
            compared = .now
            let (g, p) = (git, path)
            let d = await offMain { g.diff(p) ?? "" }
            lines = Array(d.split(separator: "\n", omittingEmptySubsequences: false).prefix(20_000)).trimmed
        }
    }
}
extension [Substring] {
    fileprivate var trimmed: [Substring] { last == "" ? Array(dropLast()) : self }
}

private struct EditCalls: View {
    let calls: [EventRow]
    @State private var open: Set<Int64> = []
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(calls.reversed()) { e in
                    EventCell(event: e, showsSession: false, expanded: open.contains(e.id)) {
                        if open.remove(e.id) == nil { open.insert(e.id) }
                    }
                }
            }
        }
    }
}

/// Two sessions side by side.
struct SessionCompare: View {
    @Environment(AppModel.self) private var model
    let session: SessionRow
    @State private var otherID: String?
    @State private var tools: [String: (Int, Int)] = [:]
    @State private var files = (0, 0)

    private var others: [SessionRow] {
        let all = model.sessions.filter { $0.id != session.id }
        return all.filter { $0.cwd == session.cwd } + all.filter { $0.cwd != session.cwd }
    }
    private var other: SessionRow? { others.first { $0.id == otherID } ?? others.first }

    var body: some View {
        if let other {
            ScrollView {
                VStack(spacing: 14) {
                    HStack {
                        Text("Compare with")
                        Picker(
                            "Compare with",
                            selection: Binding {
                                other.id
                            } set: {
                                otherID = $0
                            }
                        ) {
                            ForEach(others.prefix(200)) { s in
                                Text(
                                    "\(String(s.title.prefix(60))) (\(s.project), \(s.last.formatted(date: .abbreviated, time: .shortened)))"
                                ).tag(s.id)
                            }
                        }
                        .labelsHidden()
                        Spacer()
                    }
                    Panel("Side by side", symbol: "rectangle.split.2x1") {
                        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 9) {
                            GridRow {
                                Text("")
                                Text(session.title).lineLimit(2)
                                Text(other.title).lineLimit(2)
                            }
                            .font(.headline)
                            Divider()
                            row("Agent", other) { $0.client.name }
                            row("Model", other) { $0.model.isEmpty ? "Not recorded" : $0.model }
                            row("Project", other) { $0.project }
                            row("Branch", other) { $0.branch.isEmpty ? "None" : $0.branch }
                            row("Started", other) { $0.started.formatted(date: .abbreviated, time: .shortened) }
                            row("From start to last activity", other) {
                                Duration.seconds(max(0, $0.lastActivity.timeIntervalSince($0.started))).formatted(
                                    .units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 2))
                            }
                            Divider()
                            row("Cost", other) { Format.cost($0) }
                            row("New input tokens", other) { Format.tokens($0.tokensIn) }
                            row("Cached tokens", other) { Format.tokens($0.tokensCached) }
                            row("Tokens written", other) { Format.tokens($0.tokensOut) }
                            row("Context now", other) { Format.tokens($0.contextTokens) }
                            row("Compactions", other) { $0.compactions.formatted() }
                            Divider()
                            row("Tool calls", other) { $0.toolCalls.formatted() }
                            row("Failed calls", other) { s in
                                s.toolCalls == 0
                                    ? "0"
                                    : "\(s.toolErrors) (\((Double(s.toolErrors) / Double(s.toolCalls)).formatted(.percent.precision(.fractionLength(0)))))"
                            }
                            row("Subagents", other) { $0.subagents.formatted() }
                            cells("Files edited", files.0.formatted(), files.1.formatted())
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !tools.isEmpty {
                        Panel("Calls by tool", symbol: "wrench.and.screwdriver") {
                            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 7) {
                                ForEach(
                                    tools.sorted { ($0.value.0 + $0.value.1, $1.key) > ($1.value.0 + $1.value.1, $0.key) }.prefix(15),
                                    id: \.key
                                ) { t in
                                    cells(t.key, t.value.0.formatted(), t.value.1.formatted())
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            .task(id: ReloadKey(input: other.id, revision: model.revision)) {
                let (a, b) = (session, other)
                let r = await model.query { s in
                    (
                        try s.toolStats(since: .distantPast, session: a.id), try s.toolStats(since: .distantPast, session: b.id),
                        try s.changedFiles(a, ownOnly: true).count, try s.changedFiles(b, ownOnly: true).count
                    )
                }
                guard let r, !Task.isCancelled else { return }
                var t: [String: (Int, Int)] = [:]
                for x in r.0 { t[x.name, default: (0, 0)].0 = x.calls }
                for x in r.1 { t[x.name, default: (0, 0)].1 = x.calls }
                (tools, files) = (t, (r.2, r.3))
            }
        } else {
            ContentUnavailableView(
                "Nothing to compare with", systemImage: "rectangle.split.2x1", description: Text("This is the only session so far."))
        }
    }

    private func row(_ name: String, _ other: SessionRow, _ value: (SessionRow) -> String) -> some View {
        cells(name, value(session), value(other))
    }
    private func cells(_ name: String, _ a: String, _ b: String) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary).frame(minWidth: 170, alignment: .leading)
            Text(a).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            Text(b).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }
    }
}
