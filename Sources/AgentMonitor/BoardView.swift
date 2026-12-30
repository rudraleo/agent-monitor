import AgentMonitorCore
import SwiftUI

/// Sessions in columns by what they are doing, so the ones waiting for you stand out.
struct BoardView: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav
    let sessions: [SessionRow]
    @State private var doing: [String: EventRow] = [:]
    @State private var helpers: [String: Int] = [:]
    @State private var tasks: [String: [AgentTask]] = [:]

    private static let endedShown = 20

    private var open: [String] { sessions.filter { $0.status != .ended }.map(\.id) }

    var body: some View {
        let recent = Date.now.addingTimeInterval(-86400)
        HStack(alignment: .top, spacing: 12) {
            // Only people who use Claude projects have sessions standing by.
            ForEach(SessionStatus.allCases.filter { s in s != .standby || sessions.contains { $0.status == s } }, id: \.self) { status in
                column(status, sessions.filter { $0.status == status && (status != .ended || $0.last > recent) })
            }
        }
        .task(id: ReloadKey(input: open, revision: model.revision)) {
            let ids = open
            let found = await model.query { store in
                var latest: [String: EventRow] = [:]
                for id in ids {
                    var f = Store.EventFilter()
                    f.session = id
                    f.kinds = [.prompt, .reply, .thinking, .tool, .plan, .error]
                    f.limit = 1
                    latest[id] = try store.events(f).first
                }
                return (
                    latest, try Dictionary(uniqueKeysWithValues: ids.map { ($0, try store.tasks(session: $0)) }),
                    try store.activeSubagents(since: .now.addingTimeInterval(-60))
                )
            }
            guard let found, !Task.isCancelled else { return }
            (doing, tasks, helpers) = found
        }
    }

    private func column(_ status: SessionStatus, _ cards: [SessionRow]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Circle().fill(status.tint).frame(width: 8, height: 8)
                Text(status == .ended ? "Ended today" : status.label).font(.headline)
                Spacer()
                Text(cards.count.formatted()).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            .help(
                status == .ended
                    ? "Sessions that ended in the last 24 hours"
                    : status == .standby ? "Finished their turn. A Claude project or a background session goes on from here." : ""
            )
            .accessibilityElement(children: .combine)
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(cards.prefix(status == .ended ? Self.endedShown : cards.count)) { s in
                        Button {
                            nav.open(session: s.id)
                        } label: {
                            card(s)
                        }.buttonStyle(.plain).help("Open this session")
                    }
                    if cards.isEmpty {
                        Text("None").font(.callout).foregroundStyle(.tertiary).frame(maxWidth: .infinity).padding(.vertical, 24)
                    }
                    if status == .ended {
                        Button("See every session") { nav.showsBoard = false }.controlSize(.small).padding(.top, 2)
                    }
                }
            }
            .scrollIndicators(.automatic)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .card(padding: 12, radius: 12)
    }

    private func card(_ s: SessionRow) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 7) {
                AgentIcon(client: s.client)
                Text(s.title).font(.callout.weight(.medium)).lineLimit(2)
            }
            Text("\(s.project) · \(Format.model(s.model))").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            AgentVersionLabel(session: s).font(.caption).foregroundStyle(.secondary)
            if s.status != .ended, let e = doing[s.id] {
                HStack(spacing: 5) {
                    Image(systemName: e.kind.symbol).foregroundStyle(e.kind.tint)
                    Text(e.kind == .tool ? "\(ToolName.short(e.tool)): \(e.title)" : e.title).lineLimit(1)
                }
                .font(.caption)
            }
            if let n = helpers[s.id], s.status != .ended {
                Label(n == 1 ? "1 subagent working" : "\(n) subagents working", systemImage: "person.2").font(.caption).foregroundStyle(
                    .secondary)
            }
            if s.status != .ended, let t = tasks[s.id], !t.isEmpty {
                Label("\(t.count { $0.state == .done }) of \(t.count) tasks done", systemImage: "checklist").font(.caption).foregroundStyle(
                    .secondary)
            }
            if s.status != .ended { ContextBar(session: s) }
            HStack {
                Text(s.lastActivity, format: .relative(presentation: .named))
                Spacer()
                Text(Format.cost(s))
            }
            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9).fill(.background.opacity(0.55)))
        .overlay(
            RoundedRectangle(cornerRadius: 9).strokeBorder(
                s.status == .needsYou ? AnyShapeStyle(Palette.critical.opacity(0.6)) : AnyShapeStyle(Color.primary.opacity(0.08)))
        )
        .contentShape(Rectangle())
    }
}
