import AgentMonitorCore
import SwiftUI

struct PricesPage: View {
    @Environment(AppModel.self) private var model
    @State private var all: [ModelPrice] = []
    @State private var editing: ModelPrice?

    var body: some View {
        Form {
            Section {
                ForEach(all) { p in
                    LabeledContent {
                        Button(p.custom == nil && p.published == nil && !p.recordsOwnCost ? "Set Price…" : "Edit…") { editing = p }
                    } label: {
                        Text(Format.model(p.model))
                        Text(note(p))
                    }
                }
                if all.isEmpty { Text("No usage yet.").foregroundStyle(.secondary) }
            } header: {
                Text("Models you've used")
            } footer: {
                Text(
                    "US dollars per million tokens, in the order input, cache write, cache read, output. Changing a price also changes what past requests cost. Your price replaces fast-mode and region adjustments too."
                )
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped).frame(height: 460)
        .task(id: model.revision) { await load() }
        .sheet(item: $editing) { p in PriceSheet(price: p) { await load() } }
    }
    private func load() async { all = await model.query { try $0.prices() } ?? [] }
    private func note(_ p: ModelPrice) -> String {
        func t(_ v: Price) -> String {
            [v.input, v.write, v.read, v.output].map { "$" + $0.formatted(.number.precision(.fractionLength(0...4))) }.joined(
                separator: " · ")
        }
        if let c = p.custom { return "Your price: \(t(c))" }
        if let k = p.published { return t(k) }
        return p.recordsOwnCost
            ? "The agent records its own cost" : "No price, so \(p.requests.formatted()) requests are left out of your totals"
    }
}

struct PriceSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let price: ModelPrice
    let done: () async -> Void
    @State private var p: Price
    @State private var error: String?

    init(price: ModelPrice, done: @escaping () async -> Void) {
        self.price = price
        self.done = done
        _p = State(initialValue: price.custom ?? price.published ?? Price(input: 0, write: 0, read: 0, output: 0))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(price.model).font(.title3.weight(.semibold))
            Form {
                field("Input", $p.input)
                field("Cache write", $p.write)
                field("Cache read", $p.read)
                field("Output", $p.output)
            }
            Text("US dollars per million tokens").font(.callout).foregroundStyle(.secondary)
            if let error { Text(error).font(.callout).foregroundStyle(Palette.critical) }
            HStack {
                if price.custom != nil { Button(price.published != nil ? "Use Published Price" : "Remove Price") { save(nil) } }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save(p) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 400)
    }
    private func field(_ l: String, _ v: Binding<Double>) -> some View {
        TextField(l, value: v, format: .number.precision(.fractionLength(0...6))).multilineTextAlignment(.trailing)
    }
    private func save(_ new: Price?) {
        Task {
            error = await model.setPrice(new, for: price.model)
            guard error == nil else { return }
            await done()
            dismiss()
        }
    }
}

struct ConnectPage: View {
    @Environment(AppModel.self) private var model
    @State private var includesText = false
    @State private var results: [AgentClient: (text: String, isProblem: Bool)] = [:]
    @State private var busy: AgentClient?
    private let tool = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/agentmon").path
    private let clients: [AgentClient] = [.claudeCode, .claudeDesktop, .grokDesktop, .grokCLI, .antigravity]

    var body: some View {
        Form {
            HooksSection()
            Section {
                Toggle(isOn: $includesText) {
                    Text("Include conversations")
                    Text(
                        "Lets the agent search and read prompts, replies, commands and session names from all your projects. What it reads goes to its AI provider."
                    )
                }
                ForEach(clients.filter(model.detected.contains)) { c in
                    LabeledContent {
                        Button("Add") { add(c) }.disabled(busy != nil)
                    } label: {
                        Text(c.name)
                        if let r = results[c] {
                            Text(r.text).foregroundStyle(r.isProblem ? AnyShapeStyle(Palette.critical) : AnyShapeStyle(.secondary))
                        }
                    }
                }
            } header: {
                Text("Let agents read your history")
            } footer: {
                Text(
                    "Adds a read-only MCP server, so you can ask an agent what you spent or which session failed most. Without conversations it shares costs, counts, project and tool names. Remove it on the Extensions page."
                )
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section("Command line") {
                LabeledContent {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("'\(tool.replacingOccurrences(of: "'", with: #"'\''"#))'", forType: .string)
                    }
                } label: {
                    Text("agentmon")
                    Text((tool as NSString).abbreviatingWithTildeInPath).textSelection(.enabled)
                }
                Text("Try agentmon sessions --sort cost, agentmon usage --by day or agentmon search \"text\". Add --json for scripts.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped).fixedSize(horizontal: false, vertical: true)
    }
    private func add(_ c: AgentClient) {
        var s = MCPServer()
        (s.name, s.command, s.args) = ("agent-monitor", tool, includesText ? ["mcp", "--with-text"] : ["mcp"])
        busy = c
        Task { [s] in
            do {
                try await offMainThrowing { try AgentTools(home: ProcessInfo.processInfo.environment["AGENTMON_HOME"]).add(s, to: c) }
                results[c] = ("Added. New sessions can use it.", false)
            } catch { results[c] = (error.localizedDescription, true) }
            busy = nil
        }
    }
}

struct MachinesPage: View {
    @Environment(AppModel.self) private var model
    @State private var host = ""
    @State private var name = ""
    @State private var error: String?
    @State private var removing: Machine?

    var body: some View {
        Form {
            Section {
                ForEach(model.machines) { m in
                    LabeledContent {
                        HStack {
                            if model.syncing == m.id { ProgressView().controlSize(.small) }
                            Button("Remove", systemImage: "trash") { removing = m }.labelStyle(.iconOnly).buttonStyle(.borderless)
                            Toggle("Copy from \(m.label)", isOn: Binding(get: { m.isOn }, set: { model.setMachine(m, on: $0) }))
                                .labelsHidden()
                        }
                    } label: {
                        Text(m.label)
                        if let o = model.machineOutcomes[m.id] {
                            Text(o.problem ?? "Copied \(o.at.formatted(.relative(presentation: .named)))").foregroundStyle(
                                o.problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Palette.critical))
                        } else {
                            Text(m.isOn ? "Waiting to copy" : "Off")
                        }
                    }
                }
                if model.machines.isEmpty { Text("None yet.").foregroundStyle(.secondary) }
            } header: {
                Text("Other computers")
            } footer: {
                Text(
                    "Copies the conversations of Claude Code, Grok, Codex, Antigravity, Gemini CLI and Copilot CLI here over SSH every few minutes, whole and unencrypted, into a folder only you can open. Nothing is installed or changed on the other computer. CPU, memory and \"needs you\" are only known for this Mac."
                )
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section("Add a computer") {
                TextField("SSH address", text: $host, prompt: Text(verbatim: "me@mini.local"))
                TextField("Name", text: $name, prompt: Text("Optional"))
                if let error { Text(error).foregroundStyle(Palette.critical) }
                HStack {
                    Text("It must accept an SSH key without a password.").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Add", action: add).disabled(host.isEmpty)
                }
            }
        }
        .formStyle(.grouped).fixedSize(horizontal: false, vertical: true)
        .confirmationDialog(
            "Remove \(removing?.label ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { m in
            Button("Remove", role: .destructive) { model.removeMachine(m) }
        } message: { _ in
            Text("Its sessions and the copies of its conversations are deleted from this Mac. The other computer keeps its own.")
        }
    }
    private func add() {
        var m = Machine()
        (m.host, m.name) = (host.trimmingCharacters(in: .whitespaces), name.trimmingCharacters(in: .whitespaces))
        do {
            try Machine.check(m.host)
            guard !model.machines.contains(where: { $0.host == m.host }) else { throw ToolError("\(m.host) is already in the list.") }
            model.machines.append(m)
            (host, name, error) = ("", "", nil)
        } catch { self.error = error.localizedDescription }
    }
}

struct FunSection: View {
    @AppStorage("companion") private var companion = true
    @AppStorage("sounds") private var sounds = false
    var body: some View {
        Section("Fun") {
            Toggle(isOn: $companion) {
                Text("Show Leo")
                Text("A lion in the corner that reacts to your agents. Press ⌘B to talk to it.")
            }
            Toggle(isOn: $sounds) {
                Text("Play sounds")
                Text("When an agent starts, finishes, fails or needs you.")
            }
        }
    }
}
