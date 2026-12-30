import AgentMonitorCore
import SwiftUI

extension ExtensionKind {
    var symbol: String {
        switch self {
        case .plugin: "puzzlepiece.extension"
        case .mod: "slider.horizontal.3"
        case .skill: "book"
        case .mcp: "server.rack"
        case .hook: "link"
        case .subagent: "person.2"
        case .command: "command"
        case .memory: "text.book.closed"
        case .keybinding: "keyboard"
        case .setting: "gearshape"
        }
    }
    var explanation: String {
        switch self {
        case .plugin: "Bundles of skills, subagents, hooks and servers"
        case .mod: "Plugins that change how the agent itself looks or behaves"
        case .skill: "Instructions the agent reads when a task calls for them"
        case .mcp: "Programs and services that give the agent tools"
        case .hook: "Commands that run on their own at set moments"
        case .subagent: "Helpers with their own instructions"
        case .command: "Shortcuts typed with a slash"
        case .memory: "What the agent is told, and what it has remembered"
        case .keybinding: "Keys changed in the terminal"
        case .setting: "Preferences saved in the agent's own files"
        }
    }
}

extension PluginContents {
    var summary: String {
        func n(_ c: Int, _ one: String, _ many: String) -> String? { c == 0 ? nil : "\(c) \(c == 1 ? one : many)" }
        return [
            n(skills.count, "skill", "skills"), n(subagents.count, "subagent", "subagents"), n(commands.count, "command", "commands"),
            n(mcp.count, "MCP server", "MCP servers"), hasHooks ? "hooks" : nil, hasMods ? "a mod" : nil,
        ].compactMap { $0 }.joined(separator: ", ")
    }
}

struct ExtensionsView: View {
    @Environment(ExtensionsModel.self) private var x
    @State private var adding = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        if !x.clients.isEmpty { CardLabel(text: "Agents").padding(.leading, 10).padding(.bottom, 4) }
                        ForEach(x.clients) { c in
                            row(.agent(c), c.name, count: x.items[c].map { $0.filter { $0.kind != .setting }.count }) {
                                Image(systemName: c.symbol).foregroundStyle(c.tint)
                            }
                        }
                        if !x.marketplaces.isEmpty {
                            CardLabel(text: "Marketplaces").padding(.leading, 10).padding(.top, 18).padding(.bottom, 4)
                        }
                        ForEach(x.marketplaces) { m in
                            row(.marketplace(m.id), m.name, count: x.catalogs[m.id]?.plugins.count) {
                                Image(systemName: "storefront").foregroundStyle(.secondary)
                            }
                            .help(m.shortAddress)
                        }
                    }
                    .padding(10).padding(.top, 8)
                }
                Button {
                    adding = true
                } label: {
                    Label("Add marketplace", systemImage: "plus").frame(maxWidth: .infinity)
                }
                .controlSize(.large).padding(12)
            }
            .frame(width: 240)
            Divider()
            VStack(spacing: 0) {
                if x.busy != nil || x.notice != nil { status }
                switch x.selection {
                case .agent(let c):
                    if x.clients.contains(c) {
                        AgentExtensionsView(client: c).id(c)
                    } else {
                        NothingYet(text: "None of the agents whose setup can be shown was found on this Mac.")
                    }
                case .marketplace(let id):
                    if let m = x.marketplaces.first(where: { $0.id == id }) { MarketplaceView(market: m).id(id) } else { Spacer() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: $adding) { AddMarketplaceSheet() }
        .task { await x.load() }
    }

    private func row(_ to: ExtensionsModel.Selection, _ name: String, count: Int?, @ViewBuilder icon: () -> some View) -> some View {
        let selected = x.selection == to
        return Button {
            x.selection = to
        } label: {
            HStack(spacing: 8) {
                icon().frame(width: 20)
                Text(name).lineLimit(1).fontWeight(selected ? .medium : .regular)
                Spacer()
                if let count { Text(count.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.accentColor.opacity(selected ? 0.16 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var status: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let b = x.busy {
                ProgressView().controlSize(.small)
                Text("\(b)…")
            } else if let n = x.notice {
                Image(systemName: n.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill").foregroundStyle(
                    n.isError ? Palette.warning : Palette.good)
                Text(n.text).textSelection(.enabled).lineLimit(6)
            }
            Spacer()
            if x.busy == nil { Button("Dismiss") { x.notice = nil }.controlSize(.small) }
        }
        .font(.callout).padding(.horizontal, 20).padding(.vertical, 10).background(.quaternary.opacity(0.4))
    }
}

// MARK: One agent

struct AgentExtensionsView: View {
    @Environment(ExtensionsModel.self) private var x
    let client: AgentClient
    @State private var kind: ExtensionKind?
    @State private var search = ""
    @State private var addingServer = false
    @State private var removing: AgentExtension?
    @State private var configuring: AgentExtension?
    @State private var editing: AgentExtension?

    init(client: AgentClient, kind: ExtensionKind? = nil) {
        self.client = client
        _kind = State(initialValue: kind)
    }

    private var note: String {
        switch client {
        case .claudeCode: "Changes apply to every project and to sessions you start from now on."
        case .claudeDesktop: "Extensions and connectors are managed in Claude, under Settings. MCP servers here need Claude restarted."
        case .grokDesktop: "Formerly Cursor, and still kept in the .cursor folder. Turn plugins on or off in Grok Build, under Customize."
        case .grokCLI: "Also loads skills and servers set up for Claude and Grok Build."
        case .antigravity, .codex, .geminiCLI, .openCode, .copilotCLI, .cline, .aider: "Changes apply to sessions you start from now on."
        case .grokBot: ""
        }
    }

    var body: some View {
        let all = x.items[client] ?? []
        let kinds = ExtensionKind.allCases.filter { k in all.contains { $0.kind == k } }
        let shown = all.filter {
            (kind == nil || $0.kind == kind)
                && (search.isEmpty || "\($0.name) \($0.detail) \($0.origin)".localizedCaseInsensitiveContains(search))
        }
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(client.name).font(.title2.weight(.semibold))
                        Text(note).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Add MCP server") { addingServer = true }.disabled(x.busy != nil)
                }
                HStack {
                    // Becomes a menu when the window is too narrow for the whole row.
                    ViewThatFits(in: .horizontal) {
                        picker(kinds, all).pickerStyle(.segmented).fixedSize()
                        picker(kinds, all).pickerStyle(.menu).fixedSize()
                    }
                    Spacer(minLength: 12)
                    TextField("Search", text: $search).textFieldStyle(.roundedBorder).frame(width: 200)
                }
            }
            .padding(20)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if client == .claudeCode, kind == .setting, search.isEmpty, !x.preferences.isEmpty { PreferencesPanel() }
                    ForEach(ExtensionKind.allCases.filter { k in shown.contains { $0.kind == k } }) { k in
                        Panel(k.label, symbol: k.symbol, trailing: { Text(k.explanation).font(.caption).foregroundStyle(.secondary) }) {
                            let list = shown.filter { $0.kind == k }
                            if k == .setting {
                                ForEach(list.filter { $0.name == ($0.path as NSString).lastPathComponent }) { file in
                                    HStack {
                                        Text(file.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")).textSelection(.enabled)
                                        Button("Show in Finder") {
                                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
                                        }.controlSize(.small)
                                    }
                                    .font(.callout)
                                }
                                FactRows(
                                    facts: list.filter { $0.name != ($0.path as NSString).lastPathComponent }.map { ($0.name, $0.detail) })
                            } else {
                                ForEach(list) { e in
                                    ExtensionRow(item: e, remove: { removing = e }, configure: { configuring = e }, edit: { editing = e })
                                    if e.id != list.last?.id { Divider() }
                                }
                            }
                        }
                    }
                }
                .padding(20)
            }
            .overlay {
                if x.items[client] == nil {
                    ProgressView()
                } else if shown.isEmpty {
                    ContentUnavailableView(
                        search.isEmpty ? "Nothing is set up" : "Nothing matches", systemImage: "puzzlepiece.extension",
                        description: Text(
                            search.isEmpty ? "Choose a marketplace on the left to add something." : "Try another word or kind."))
                }
            }
        }
        .sheet(isPresented: $addingServer) { AddServerSheet(first: client) }
        .sheet(item: $configuring) { ConfigureSheet(item: $0) }
        .sheet(item: $editing) { TextFileSheet(item: $0) }
        .confirmationDialog(
            "Remove \(removing?.name ?? "") from \(client.name)?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
        ) { e in
            Button("Remove", role: .destructive) { Task { await x.remove(e) } }
        } message: {
            Text(consequence($0))
        }
    }

    private func picker(_ kinds: [ExtensionKind], _ all: [AgentExtension]) -> some View {
        Picker("Kind", selection: $kind) {
            Text("All").tag(ExtensionKind?.none)
            ForEach(kinds) { k in Text("\(k.label) \(all.filter { $0.kind == k }.count)").tag(ExtensionKind?.some(k)) }
        }
        .labelsHidden()
    }

    private func consequence(_ e: AgentExtension) -> String {
        if e.origin == "Shared" {
            return
                "This is in the shared folder, so Grok CLI, Grok Build and any skill folder linked to it lose it too. It goes to the Trash."
        }
        return switch e.kind {
        case .skill, .subagent, .command: "It goes to the Trash, so you can put it back."
        case .mcp: "Its settings are deleted, including any keys saved with it."
        case _ where client == .grokDesktop: "Its folder goes to the Trash, so you can put it back."
        default: "It is uninstalled along with everything it added. You can install it again from its marketplace."
        }
    }
}

private struct ExtensionRow: View {
    @Environment(ExtensionsModel.self) private var x
    let item: AgentExtension
    let remove: () -> Void
    let configure: () -> Void
    let edit: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(item.name).font(.callout.weight(.semibold)).foregroundStyle(item.enabled == false ? .secondary : .primary)
                    if !item.version.isEmpty {
                        Text(String(item.version.prefix(12))).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                    }
                    if !item.origin.isEmpty { Text(item.origin).font(.caption).foregroundStyle(.secondary) }
                }
                if !item.detail.isEmpty {
                    Text(item.detail).font(item.kind == .mcp || item.kind == .hook ? .caption.monospaced() : .caption)
                        .foregroundStyle(.secondary).lineLimit(2).help(item.detail)
                }
                if !item.contents.isEmpty { Text("Adds \(item.contents.summary)").font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 20)
            if item.actions.contains(.toggle) {
                Toggle(item.name, isOn: Binding(get: { item.enabled ?? false }, set: { on in Task { await x.setEnabled(item, on) } }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small).disabled(x.busy != nil)
            } else if let on = item.enabled {
                Text(on ? "On" : "Off").font(.caption).foregroundStyle(.secondary)
            }
            if item.kind == .memory || item.kind == .keybinding { Button("Edit", action: edit).controlSize(.small).disabled(x.busy != nil) }
            if item.isManaged || !item.path.isEmpty { menu }
        }
    }

    private var menu: some View {
        Menu {
            if item.actions.contains(.edit) { Button("Edit…", action: edit) }
            if item.actions.contains(.configure) { Button("Configure…", action: configure) }
            if item.actions.contains(.update) { Button("Update") { Task { await x.update(item) } } }
            if item.actions.contains(.copy) {
                Menu("Copy to") {
                    ForEach(x.clients.filter { $0 != item.client && AgentTools.canCopy(item.kind, to: $0) }) { c in
                        Button(c.name) { Task { await x.copy(item, to: c) } }
                            .disabled((x.items[c] ?? []).contains { $0.kind == item.kind && $0.key == item.key && $0.isManaged })
                    }
                }
            }
            if !item.path.isEmpty {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)]) }
            }
            if item.actions.contains(.remove) {
                Divider()
                Button("Remove…", role: .destructive, action: remove)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(x.busy != nil)
        .accessibilityLabel("Actions for \(item.name)")
    }
}

// MARK: One marketplace

struct MarketplaceView: View {
    @Environment(ExtensionsModel.self) private var x
    let market: Marketplace
    @State private var search = ""
    @State private var open: String?
    @State private var installing: CatalogPlugin?
    @State private var removing: AgentClient?

    var body: some View {
        let catalog = x.catalogs[market.id]
        let shown = (catalog?.plugins ?? []).filter {
            search.isEmpty || "\($0.name) \($0.detail) \($0.category)".localizedCaseInsensitiveContains(search)
        }
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(market.name).font(.title2.weight(.semibold))
                        Text(market.shortAddress).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        if let d = catalog?.detail, !d.isEmpty { Text(d).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
                    }
                    Spacer()
                    Button("Refresh") { Task { await x.loadCatalog(market, refresh: true) } }
                    if !market.isDirectory {
                        Menu("Remove") {
                            ForEach(market.clients.sorted { $0.name < $1.name }) { c in Button("From \(c.name)…") { removing = c } }
                            if market.clients.isEmpty { Button("From this list") { x.forget(market) } }
                        }
                        .fixedSize().disabled(x.busy != nil)
                    }
                }
                HStack {
                    if let catalog {
                        Text(
                            "\(catalog.plugins.count.formatted()) \(catalog.plugins.count == 1 ? "plugin" : "plugins"), read \(catalog.fetched.formatted(.relative(presentation: .named)))"
                        )
                        if !market.isDirectory {
                            Text(
                                market.clients.isEmpty
                                    ? "Not added to any agent yet" : "Added to \(market.clients.map(\.name).sorted().formatted())")
                        }
                    }
                    Spacer()
                    TextField("Search plugins", text: $search).textFieldStyle(.roundedBorder).frame(width: 240)
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .padding(20)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(shown) { p in row(p) }
                }
                .padding(20)
            }
            .overlay {
                if let problem = x.problems[market.id] {
                    ContentUnavailableView(
                        "This marketplace couldn't be read", systemImage: "exclamationmark.triangle", description: Text(problem))
                } else if catalog == nil {
                    ProgressView("Reading the marketplace")
                } else if shown.isEmpty {
                    ContentUnavailableView("Nothing matches", systemImage: "magnifyingglass", description: Text("Try another word."))
                }
            }
        }
        .task { await x.loadCatalog(market) }
        .sheet(item: $installing) { InstallSheet(plugin: $0, market: market) }
        .confirmationDialog(
            "Remove \(market.name) from \(removing?.name ?? "")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
        ) { c in
            Button("Remove", role: .destructive) { Task { await x.removeMarketplace(market, from: c) } }
        } message: { c in
            Text("\(c.name) also uninstalls every plugin that came from it.")
        }
    }

    private func row(_ p: CatalogPlugin) -> some View {
        let have = Marketplaces.installable.filter { x.isInstalled(p, from: market, in: $0) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Button {
                    withAnimation(.snappy(duration: 0.15)) { open = open == p.id ? nil : p.id }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).rotationEffect(
                            .degrees(open == p.id ? 90 : 0))
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(p.name).font(.callout.weight(.semibold))
                                if !p.category.isEmpty { Text(p.category).font(.caption).foregroundStyle(.secondary) }
                                if p.installs > 0 {
                                    Text("\(Format.tokens(p.installs)) installs").font(.caption).foregroundStyle(.tertiary)
                                }
                            }
                            if !p.detail.isEmpty {
                                Text(p.detail).font(.caption).foregroundStyle(.secondary).lineLimit(open == p.id ? nil : 2)
                                    .multilineTextAlignment(.leading)
                            }
                        }
                        Spacer(minLength: 12)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if !have.isEmpty { Pill(text: "In \(have.map(\.name).formatted())", tint: Palette.good) }
                Button("Install") { installing = p }.disabled(x.busy != nil)
            }
            if open == p.id { ContentsView(plugin: p).padding(.leading, 20) }
        }
        .card()
    }
}

/// What a plugin adds, fetched when it is first looked at.
private struct ContentsView: View {
    @Environment(ExtensionsModel.self) private var x
    let plugin: CatalogPlugin

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch x.contents[plugin] {
            case nil:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Looking inside")
                }
            case .failure(let e): Text(e.localizedDescription)
            case .success(let c):
                if c.isEmpty { Text("No skills, subagents, commands, hooks or servers were found in it.") }
                FactRows(
                    facts: [
                        ("Skills", c.skills.joined(separator: ", ")), ("Subagents", c.subagents.joined(separator: ", ")),
                        ("Commands", c.commands.map { "/" + $0 }.joined(separator: ", ")), ("MCP servers", c.mcp.joined(separator: ", ")),
                        ("Hooks", c.hasHooks ? "Runs commands on its own" : ""), ("Mod", c.hasMods ? "Changes Claude Code itself" : ""),
                    ].filter { !$0.1.isEmpty })
            }
            let source = plugin.repo.replacingOccurrences(of: ".git", with: "")
            if source.hasPrefix("https://"), let u = URL(string: source) { Link("View the source", destination: u) }
        }
        .font(.callout).foregroundStyle(.secondary)
        .task { await x.loadContents(plugin) }
    }
}

// MARK: Sheets

private struct Sheet<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ExtensionsModel.self) private var x
    let title: String, action: String, enabled: Bool
    var error: String?
    let run: () async -> Void
    @ViewBuilder var content: Content
    @State private var running = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title3.weight(.semibold))
            content
            if let error {
                Text(error).font(.callout).foregroundStyle(Palette.critical).textSelection(.enabled).fixedSize(
                    horizontal: false, vertical: true)
            }
            HStack {
                if running { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(running)
                Button(action) {
                    Task {
                        running = true
                        await run()
                        running = false
                    }
                }
                .keyboardShortcut(.defaultAction).disabled(!enabled || running || x.busy != nil)
            }
        }
        .padding(24).frame(width: 520).interactiveDismissDisabled(running)
    }
}

private struct AgentChoices: View {
    let clients: [AgentClient]
    var taken: Set<AgentClient> = []
    @Binding var chosen: Set<AgentClient>
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(clients) { c in
                Toggle(
                    isOn: Binding(
                        get: { taken.contains(c) || chosen.contains(c) }, set: { if $0 { chosen.insert(c) } else { chosen.remove(c) } })
                ) {
                    Text(taken.contains(c) ? "\(c.name), already installed" : c.name)
                }
                .disabled(taken.contains(c))
            }
        }
    }
}

struct AddMarketplaceSheet: View {
    @Environment(ExtensionsModel.self) private var x
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var error: String?

    private func look() async {
        error = nil
        do {
            try await x.addMarketplace(address)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    var body: some View {
        Sheet(
            title: "Add a marketplace", action: "Look inside", enabled: !address.isEmpty, error: error,
            run: look
        ) {
            TextField("owner/repo or https://github.com/owner/repo", text: $address).textFieldStyle(.roundedBorder)
            Text("You'll see every plugin it offers. Nothing is installed until you choose something.").font(.callout).foregroundStyle(
                .secondary)
        }
    }
}

struct InstallSheet: View {
    @Environment(ExtensionsModel.self) private var x
    @Environment(\.dismiss) private var dismiss
    let plugin: CatalogPlugin
    let market: Marketplace
    @State private var chosen: Set<AgentClient> = []

    private func install() async {
        _ = await x.install(plugin, from: market, to: Marketplaces.installable.filter(chosen.contains))
        dismiss()
    }

    var body: some View {
        let taken = Set(Marketplaces.installable.filter { x.isInstalled(plugin, from: market, in: $0) })
        Sheet(
            title: "Install \(plugin.name)", action: "Install", enabled: !chosen.isEmpty,
            run: install
        ) {
            ContentsView(plugin: plugin)
            Divider()
            AgentChoices(
                clients: (plugin.repo.isEmpty ? [.claudeCode] : Marketplaces.installable).filter(x.clients.contains), taken: taken,
                chosen: $chosen)
            Text(
                "Plugins can run commands on this Mac with your permissions. Install only from people you trust. Some are written for one agent and do less in others."
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct AddServerSheet: View {
    @Environment(ExtensionsModel.self) private var x
    @Environment(\.dismiss) private var dismiss
    let first: AgentClient
    @State private var name = ""
    @State private var command = ""
    @State private var values = ""
    @State private var chosen: Set<AgentClient> = []
    @State private var error: String?
    var body: some View {
        let isWeb = command.hasPrefix("http")
        Sheet(
            title: "Add an MCP server", action: "Add", enabled: !name.isEmpty && !command.isEmpty && !chosen.isEmpty, error: error,
            run: {
                error = nil
                do {
                    let s = try MCPServer(name: name, typed: command, values: values)
                    if await x.add(s, to: x.clients.filter(chosen.contains)) { dismiss() } else { error = x.notice?.text }
                } catch { self.error = error.localizedDescription }
            }
        ) {
            Form {
                TextField("Name", text: $name, prompt: Text("playwright"))
                TextField("Command or address", text: $command, prompt: Text("npx @playwright/mcp@latest"))
                TextField(
                    isWeb ? "Headers" : "Variables", text: $values, prompt: Text(isWeb ? "Authorization: Bearer …" : "API_KEY=…"),
                    axis: .vertical
                ).lineLimit(2...5)
            }
            Text(
                "One \(isWeb ? "header" : "variable") on each line. Values are saved in the agent's own settings file as plain text, which is how these agents store them."
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            AgentChoices(clients: x.clients, chosen: $chosen)
        }
        .onAppear { chosen = [first] }
    }
}

struct ConfigureSheet: View {
    @Environment(ExtensionsModel.self) private var x
    @Environment(\.dismiss) private var dismiss
    let item: AgentExtension
    @State private var options: [AgentTools.Option]?
    @State private var original: [String: String] = [:]
    @State private var error: String?
    var body: some View {
        // Only what was changed is sent, so a saved key is never overwritten by an empty field.
        let changed = Dictionary(uniqueKeysWithValues: (options ?? []).filter { $0.value != original[$0.id] }.map { ($0.id, $0.value) })
        Sheet(
            title: "Configure \(item.name)", action: "Save", enabled: !changed.isEmpty, error: error,
            run: {
                let tools = x.tools
                let item = item
                if await x.change("Saving \(item.name)", done: "\(item.name) was saved.", { try tools.save(options: changed, for: item) }) {
                    dismiss()
                } else {
                    error = x.notice?.text
                }
            }
        ) {
            if options == nil, error == nil { ProgressView() }
            ForEach(Binding(get: { options ?? [] }, set: { options = $0 })) { $o in
                VStack(alignment: .leading, spacing: 4) {
                    Text(o.title + (o.isRequired ? " (required)" : "")).font(.callout.weight(.medium))
                    if o.isOnOff {
                        Toggle("On", isOn: Binding(get: { o.value == "true" }, set: { o.value = $0 ? "true" : "false" }))
                    } else if !o.choices.isEmpty {
                        Picker(o.title, selection: $o.value) {
                            if !o.choices.contains(o.value) { Text("Not set").tag(o.value) }
                            ForEach(o.choices, id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden()
                    } else if o.isSecret {
                        SecureField(o.title, text: $o.value, prompt: Text(o.isSet ? "Saved. Type to replace it." : "Not set"))
                            .labelsHidden()
                    } else {
                        TextField(o.title, text: $o.value).labelsHidden()
                    }
                    if !o.detail.isEmpty {
                        Text(o.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .textFieldStyle(.roundedBorder)
        .task {
            let tools = x.tools
            let item = item
            do {
                let o = try await offMainThrowing { try tools.options(item) }
                original = Dictionary(uniqueKeysWithValues: o.map { ($0.id, $0.value) })
                options = o
            } catch { self.error = error.localizedDescription }
        }
    }
}
