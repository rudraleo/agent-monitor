import AgentMonitorCore
import SwiftUI

/// Claude Code conversations running inside the app.
@MainActor @Observable final class LiveRuns {
    @MainActor @Observable final class Run: Identifiable {
        enum Entry {
            case you(String)
            case agent(String)
            case tool(String, String)
            case problem(String)
            case note(String)
        }
        let id = UUID()
        let folder: String
        fileprivate(set) var entries: [(id: Int, entry: Entry)] = []
        fileprivate(set) var questions: [LiveRun.Question] = []
        fileprivate(set) var session: String?
        fileprivate(set) var isBusy = false
        fileprivate(set) var hasEnded = false
        fileprivate(set) var cost: Double?
        @ObservationIgnored fileprivate var process: LiveRun?
        init(folder: String) { self.folder = folder }

        fileprivate func add(_ e: Entry) { entries.append((entries.count, e)) }

        func send(_ text: String) {
            guard !hasEnded else { return }
            add(.you(text))
            isBusy = true
            process?.send(text)
        }
        func answer(_ q: LiveRun.Question, allow: Bool) {
            process?.answer(q, allow: allow)
            questions.removeAll { $0.id == q.id }
            if !allow { add(.note("You said no to \(ToolName.short(q.tool)).")) }
        }
        func interrupt() { process?.interrupt() }
        func stop() { process?.stop() }

        fileprivate func received(_ e: LiveRun.Event) {
            switch e {
            case .started(let s): session = "claudeCode:\(s)"
            case .text(let t):
                if case .agent(let sofar)? = entries.last?.entry {
                    entries[entries.count - 1].entry = .agent(sofar + t)
                } else if !t.allSatisfy(\.isNewline) {
                    add(.agent(t))
                }
            case .thinking: break
            case .tool(let name, let title): add(.tool(name, title))
            case .toolFailed(let why): add(.problem(why))
            case .asks(let q): questions.append(q)
            case .withdrawn(let id): questions.removeAll { $0.id == id }
            case .turnDone(let c, let why):
                isBusy = false
                cost = c ?? cost
                if let why { add(.problem(why)) }
            case .ended(let why):
                isBusy = false
                hasEnded = true
                questions = []
                add(why.map { .problem($0) } ?? .note("This conversation has ended. You can resume it from Sessions."))
            }
        }
    }

    private(set) var all: [Run] = []

    func start(_ l: AgentLaunch) throws -> Run {
        let r = Run(folder: l.folder)
        // One stream feeds the view, so pieces of text stay in order.
        let (events, feed) = AsyncStream.makeStream(of: LiveRun.Event.self)
        r.process = try LiveRun(l) { e in
            feed.yield(e)
            if case .ended = e { feed.finish() }
        }
        Task { for await e in events { r.received(e) } }
        all.append(r)
        let text = l.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { r.send(text) }
        return r
    }

    func close(_ r: Run) {
        r.stop()
        all.removeAll { $0.id == r.id }
    }
    func stopAll() { for r in all { r.stop() } }
}

struct RunWindow: View {
    @Environment(LiveRuns.self) private var runs
    let id: UUID?
    var body: some View {
        if let r = runs.all.first(where: { $0.id == id }) {
            RunView(run: r).navigationTitle((r.folder as NSString).lastPathComponent)
                .onDisappear { runs.close(r) }
        } else {
            ContentUnavailableView(
                "This conversation is closed", systemImage: "terminal",
                description: Text("Resume it from Sessions, or start a new one with ⌘N."))
        }
    }
}

struct RunView: View {
    let run: LiveRuns.Run
    @State private var text = ""

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if run.entries.isEmpty { Text("Type a message to start.").foregroundStyle(.secondary) }
                    ForEach(run.entries, id: \.id) { row($0.entry) }
                    if run.isBusy, run.questions.isEmpty {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Working").foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(20).frame(maxWidth: 860, alignment: .leading).frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom)
            if let q = run.questions.first { ask(q) }
            HStack(alignment: .bottom, spacing: 10) {
                TextField("Message", text: $text, prompt: Text("Message Claude Code"), axis: .vertical).lineLimit(1...8).textFieldStyle(
                    .roundedBorder
                )
                .onSubmit(send)
                if run.isBusy { Button("Stop", systemImage: "stop.fill") { run.interrupt() }.help("Stop this reply") }
                Button("Send", action: send).buttonStyle(.borderedProminent).disabled(blocked)
            }
            .padding(14).disabled(run.hasEnded)
            HStack {
                Text((run.folder as NSString).abbreviatingWithTildeInPath)
                Spacer()
                if let c = run.cost { Text("\(Format.cost(c)) at API prices") }
            }
            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 14).padding(.bottom, 10)
        }
        .frame(minWidth: 520, minHeight: 420)
    }

    private var blocked: Bool { run.hasEnded || run.isBusy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private func send() {
        guard !blocked else { return }
        run.send(text)
        text = ""
    }

    @ViewBuilder private func row(_ e: LiveRuns.Run.Entry) -> some View {
        switch e {
        case .you(let t):
            Text(t).textSelection(.enabled).padding(10).background(RoundedRectangle(cornerRadius: 8).fill(Palette.blue.opacity(0.14)))
        case .agent(let t): MarkdownView(t)
        case .tool(let name, let title):
            Label {
                Text("\(Text(ToolName.short(name)).fontWeight(.semibold))  \(Text(title).foregroundStyle(.secondary))")
            } icon: {
                Image(systemName: "wrench.and.screwdriver").foregroundStyle(Palette.aqua)
            }
            .font(.callout).lineLimit(2)
        case .problem(let t):
            Label(t, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(Palette.critical).lineLimit(6).textSelection(
                .enabled)
        case .note(let t): Text(t).font(.callout).foregroundStyle(.secondary)
        }
    }

    private func ask(_ q: LiveRun.Question) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Claude Code wants to use \(ToolName.short(q.tool))").font(.headline)
            ScrollView {
                Text(q.detail).font(.callout.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 180)
            HStack {
                if run.questions.count > 1 { Text("\(run.questions.count - 1) more waiting").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                // No keyboard shortcut allows anything, so a stray Return can't approve a command.
                Button("Don't Allow") { run.answer(q, allow: false) }
                Button("Allow Once") { run.answer(q, allow: true) }
            }
        }
        .card(padding: 14, radius: 10).padding(.horizontal, 14)
    }
}
