import AgentMonitorCore
import SwiftUI

/// Command-K: type to reach any page, agent setup, marketplace or session.
struct CommandPalette: View {
    private struct Item: Identifiable {
        var id: String
        var title: String
        var detail = ""
        /// Matched but not shown, such as a session's id.
        var hidden = ""
        var symbol: String
        var tint: Color = .secondary
        var group: String
        var run: () -> Void
    }

    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav
    @Environment(ExtensionsModel.self) private var extensions
    @Environment(\.openSettings) private var openSettings
    @State private var query: String
    @State private var selected = 0
    @FocusState private var focused: Bool

    init(query: String = "") { _query = State(initialValue: query) }

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var items: [Item] {
        let pages = Page.allCases.map { p in
            Item(id: "page:\(p.rawValue)", title: p.rawValue, symbol: p.symbol, group: "Pages") { nav.page = p }
        }
        let actions = [
            Item(
                id: "start", title: "Start an agent", detail: "New session in the terminal or this app", symbol: "plus.circle",
                group: "Pages"
            ) { nav.launchShown = true },
            Item(id: "board", title: "Session board", detail: "Sessions by status", symbol: "rectangle.split.3x1", group: "Pages") {
                nav.showsBoard = true
                nav.page = .sessions
            },
            Item(id: "settings", title: "Settings", detail: "Login, saved conversations, updates", symbol: "gearshape", group: "Pages") {
                openSettings()
            },
        ]
        let sessions = model.live + model.sessions.filter { $0.status == .ended }
        let sessionItems = sessions.map { s in
            Item(
                id: s.id, title: s.title, detail: "\(s.project) · \(s.status.label)",
                hidden: "\(s.cwd) \(s.nativeID) \(s.model) \(s.client.name)",
                symbol: s.client.symbol, tint: s.client.tint, group: "Sessions"
            ) { nav.open(session: s.id) }
        }
        if trimmed.isEmpty { return Array(sessionItems.prefix(5)) + pages + actions }
        let setups =
            extensions.clients.map { c in
                Item(
                    id: "setup:\(c.rawValue)", title: "\(c.name) extensions", detail: "Plugins, skills and MCP servers", symbol: c.symbol,
                    tint: c.tint, group: "Extensions"
                ) {
                    extensions.selection = .agent(c)
                    nav.page = .extensions
                }
            }
            + extensions.marketplaces.map { m in
                Item(id: "market:\(m.id)", title: m.name, detail: "Marketplace", symbol: "storefront", group: "Extensions") {
                    extensions.selection = .marketplace(m.id)
                    nav.page = .extensions
                }
            }
        func find(_ list: [Item], _ limit: Int) -> [Item] {
            Array(QuickFind.rank(list, query: trimmed, title: \.title, detail: { $0.detail + " " + $0.hidden }).prefix(limit))
        }
        let ask = Item(id: "ask", title: "Ask: \(trimmed)", detail: "Answered on this Mac", symbol: "sparkles", group: "Ask") {
            nav.ask(trimmed)
        }
        return find(pages + actions, 5) + find(sessionItems, 8) + find(setups, 4) + [ask]
    }

    var body: some View {
        let items = items
        ZStack(alignment: .top) {
            Color.black.opacity(0.25).contentShape(Rectangle()).onTapGesture { close() }.accessibilityHidden(true)
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Go to a page or session, or ask a question", text: $query)
                        .textFieldStyle(.plain).focused($focused)
                        .onSubmit { run(items) }
                        .onKeyPress(.downArrow) { move(1, items.count) }
                        .onKeyPress(.upArrow) { move(-1, items.count) }
                        .onKeyPress(.escape) {
                            close()
                            return .handled
                        }
                }
                .font(.title3).padding(14)
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                                if i == 0 || items[i - 1].group != item.group {
                                    CardLabel(text: item.group).padding(.leading, 10).padding(.top, i == 0 ? 2 : 8).padding(.bottom, 2)
                                }
                                Button {
                                    selected = i
                                    run(items)
                                } label: {
                                    row(item, isSelected: i == selected)
                                }
                                .buttonStyle(.plain).id(item.id)
                                .accessibilityAddTraits(i == selected ? .isSelected : [])
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 420)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: selected) { if items.indices.contains(selected) { proxy.scrollTo(items[selected].id) } }
                }
            }
            .frame(width: 620)
            .background(RoundedRectangle(cornerRadius: 14).fill(.regularMaterial))
            .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .windowBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.12)))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .shadow(color: .black.opacity(0.3), radius: 24, y: 10)
            .padding(.top, 70)
            .onExitCommand { close() }
        }
        .onAppear { focused = true }
        .onChange(of: query) { selected = 0 }
    }

    private func row(_ item: Item, isSelected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: item.symbol).foregroundStyle(item.tint).frame(width: 20)
            Text(item.title).lineLimit(1)
            Spacer(minLength: 12)
            Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(isSelected ? Color.accentColor.opacity(0.22) : .clear))
        .contentShape(Rectangle())
    }

    private func move(_ by: Int, _ count: Int) -> KeyPress.Result {
        selected = min(max(selected + by, 0), max(count - 1, 0))
        return .handled
    }

    private func run(_ items: [Item]) {
        guard items.indices.contains(selected) else { return }
        close()
        items[selected].run()
    }

    private func close() { nav.paletteShown = false }
}
