import AgentMonitorCore
import Charts
import SwiftUI

/// When agents are busy: tool calls for each hour of the week.
struct BusyHoursPanel: View {
    let hours: [BusyHour]

    var body: some View {
        let calendar = Calendar.current
        let days = (0..<7).map { (calendar.firstWeekday - 1 + $0) % 7 }
        let counts = Dictionary(hours.map { ($0.weekday * 24 + $0.hour, $0.calls) }, uniquingKeysWith: +)
        let most = max(counts.values.max() ?? 0, 1)
        Panel("When agents work", symbol: "calendar") {
            if let top = hours.max(by: { $0.calls < $1.calls }) {
                Text("Busiest: \(calendar.weekdaySymbols[top.weekday]) at \(Self.hour(top.hour)), \(Format.calls(top.calls))").font(
                    .caption
                ).foregroundStyle(.secondary)
            }
        } content: {
            Grid(horizontalSpacing: 2, verticalSpacing: 2) {
                ForEach(days, id: \.self) { d in
                    GridRow {
                        Text(calendar.shortWeekdaySymbols[d]).font(.caption2).foregroundStyle(.secondary).gridColumnAlignment(.leading)
                            .frame(width: 30, alignment: .leading)
                        ForEach(0..<24, id: \.self) { h in
                            let n = counts[d * 24 + h] ?? 0
                            RoundedRectangle(cornerRadius: 2.5)
                                .fill(
                                    n == 0
                                        ? AnyShapeStyle(.quaternary.opacity(0.5))
                                        : AnyShapeStyle(Palette.blue.opacity(Self.strength(n, most)))
                                )
                                .frame(maxWidth: .infinity, minHeight: 14, maxHeight: .infinity)
                                .help("\(calendar.weekdaySymbols[d]) at \(Self.hour(h)): \(Format.calls(n))")
                                .accessibilityHidden(true)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(calendar.weekdaySymbols[d]), \((0..<24).reduce(0) { $0 + (counts[d * 24 + $1] ?? 0) }) calls")
                }
                GridRow {
                    Text("")
                    ForEach(0..<24, id: \.self) { h in
                        Text(h % 6 == 0 ? Self.hour(h) : "").font(.caption2).foregroundStyle(.secondary).fixedSize().frame(
                            width: 0, height: 12, alignment: .leading
                        ).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(minHeight: 130)
            HStack(spacing: 4) {
                Text("Fewer")
                ForEach([0.05, 0.25, 0.5, 1], id: \.self) { f in
                    RoundedRectangle(cornerRadius: 2).fill(Palette.blue.opacity(Self.strength(Int((f * Double(most)).rounded(.up)), most)))
                        .frame(width: 12, height: 10)
                }
                Text("More tool calls")
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
    }

    /// A square root keeps quiet hours visible beside very busy ones.
    private static func strength(_ n: Int, _ most: Int) -> Double { 0.15 + 0.85 * (Double(n) / Double(most)).squareRoot() }
    private static func hour(_ h: Int) -> String {
        (Calendar.current.date(from: DateComponents(year: 2026, month: 1, day: 15, hour: h)) ?? .now).formatted(.dateTime.hour())
    }
}

enum HealthLevel {
    static func tint(_ score: Int) -> Color { score >= 80 ? Palette.good : score >= 50 ? Palette.warning : Palette.critical }
    static func word(_ score: Int) -> String { score >= 80 ? "Good" : score >= 50 ? "Needs a look" : "Poor" }
}

/// The score and every part of it, so nothing about it is a mystery.
struct HealthPanel: View {
    let checks: [HealthCheck]
    var body: some View {
        let score = Health.score(checks)
        Panel("Health", symbol: "heart.text.square") {
            Pill(text: "\(score) · \(HealthLevel.word(score))", tint: HealthLevel.tint(score))
        } content: {
            ForEach(checks) { c in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(c.name).font(.callout)
                        Spacer()
                        Text("\(c.score)").font(.callout.monospacedDigit().weight(.medium))
                    }
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.quaternary)
                            Capsule().fill(HealthLevel.tint(c.score)).frame(width: g.size.width * Double(c.score) / 100)
                        }
                    }
                    .frame(height: 4).accessibilityHidden(true)
                    Text(c.reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
            Text("Last 7 days. The score is the average of these parts.").font(.caption).foregroundStyle(.tertiary)
        }
    }
}

/// What agents call just before and after one tool.
struct ToolOrderView: View {
    @Environment(AppModel.self) private var model
    let tool: String
    let since: Date
    @State private var before: [ToolStep] = []
    @State private var after: [ToolStep] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if before.isEmpty && after.isEmpty {
                ContentUnavailableView(
                    "No order to show", systemImage: "arrow.right.arrow.left",
                    description: Text("This tool was never called next to another in this range.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack {
                    CardLabel(text: "Called just before")
                    Spacer()
                    CardLabel(text: "Called just after")
                }
                FlowDiagram(
                    sources: items(before), targets: items(after), symbol: "wrench.and.screwdriver", title: ToolName.short(tool),
                    detail: "this tool")
                Text("Share of calls, by the same agent in the same session.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: ReloadKey(input: "\(tool)|\(since.timeIntervalSince1970)", revision: model.revision)) {
            let (t, s) = (tool, since)
            guard let r = await model.query({ try $0.neighbours(of: t, since: s) }), !Task.isCancelled else { return }
            (before, after) = (r.before, r.after)
        }
    }

    private func items(_ steps: [ToolStep]) -> [FlowItem] {
        FlowItem.top(
            steps.map { s in
                // Two servers can offer tools with the same short name.
                let short = ToolName.short(s.tool)
                let twice = steps.contains { $0.tool != s.tool && ToolName.short($0.tool) == short }
                return FlowItem(
                    name: twice ? s.tool : short, value: Double(s.calls), symbol: "wrench.and.screwdriver",
                    tint: s.tool == tool ? Palette.orange : Palette.blue)
            })
    }
}

/// How a session handed out work: which subagents, when, and what they used.
struct DelegationView: View {
    @Environment(AppModel.self) private var model
    let session: String
    let agents: [SubagentRow]
    @Binding var selection: String?
    @State private var tools: [ToolStep] = []
    @State private var chosen: Date?

    private var types: [String] { Set(agents.map(\.type)).sorted { a, b in (count(a), b) > (count(b), a) } }
    private func count(_ t: String) -> Int { agents.count { $0.type == t } }
    private func tint(_ t: String) -> Color { Palette.color(slot: types.firstIndex(of: t) ?? Palette.series.count) }
    private func name(_ t: String) -> String { t.isEmpty ? "No type" : t }

    var body: some View {
        let batches = SubagentBatch.split(agents)
        ScrollView {
            VStack(spacing: 14) {
                if let batch = batches.first(where: { $0.id == chosen }) ?? batches.first {
                    Panel("Timeline", symbol: "chart.bar.xaxis") {
                        if batches.count > 1 {
                            Picker("Batch", selection: Binding(get: { batch.id }, set: { chosen = $0 })) {
                                ForEach(batches) { b in
                                    Text(
                                        "\(b.start.formatted(date: .abbreviated, time: .shortened)), \(b.agents.count) \(b.agents.count == 1 ? "subagent" : "subagents")"
                                    ).tag(b.id)
                                }
                            }
                            .labelsHidden().controlSize(.small).fixedSize()
                        }
                    } content: {
                        timeline(batch)
                    }
                }
                Panel("Who did what", symbol: "point.3.connected.trianglepath.dotted") {
                    FlowDiagram(
                        sources: FlowItem.top(
                            types.map { FlowItem(name: name($0), value: Double(count($0)), symbol: "person", tint: tint($0)) }),
                        targets: FlowItem.top(
                            tools.map {
                                FlowItem(
                                    name: ToolName.short($0.tool), value: Double($0.calls), symbol: "wrench.and.screwdriver",
                                    tint: Palette.blue)
                            }),
                        symbol: "person.2", title: agents.count.formatted(), detail: agents.count == 1 ? "subagent" : "subagents")
                    Text("Left: subagents started, by type. Right: share of their tool calls.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .task(id: ReloadKey(input: session, revision: model.revision)) {
            let s = session
            tools = await model.query { try $0.subagentTools(session: s) } ?? []
        }
    }

    private func timeline(_ b: SubagentBatch) -> some View {
        let span = max(b.end.timeIntervalSince(b.start), 1)
        return VStack(alignment: .leading, spacing: 6) {
            Text(
                "\(b.agents.count == 1 ? "1 subagent" : "\(b.agents.count) subagents, up to \(b.atOnce) at once"), over \(Format.ms(span * 1000))"
            ).font(.caption).foregroundStyle(.secondary)
            // The few that ran long enough to matter come first when there are many.
            let shown =
                b.agents.count > 40
                ? Array(b.agents.sorted { $0.last.timeIntervalSince($0.started) > $1.last.timeIntervalSince($1.started) }.prefix(40)).sorted
                { $0.started < $1.started } : b.agents
            ForEach(shown) { a in
                Button {
                    selection = selection == a.id ? nil : a.id
                } label: {
                    HStack(spacing: 10) {
                        Text(a.description.isEmpty ? name(a.type) : a.description).font(.caption).lineLimit(1).frame(
                            width: 190, alignment: .leading)
                        GeometryReader { g in
                            let x = a.started.timeIntervalSince(b.start) / span * g.size.width
                            let w = max(4, a.last.timeIntervalSince(a.started) / span * g.size.width)
                            Capsule().fill(.quaternary.opacity(0.5)).frame(height: 1).frame(maxHeight: .infinity)
                            RoundedRectangle(cornerRadius: 3).fill(tint(a.type)).frame(
                                width: min(w, g.size.width - min(x, g.size.width - 4))
                            )
                            .offset(x: min(x, g.size.width - 4))
                        }
                        .frame(height: 12)
                        Text(Format.ms(a.last.timeIntervalSince(a.started) * 1000)).font(.caption.monospacedDigit()).foregroundStyle(
                            .secondary
                        ).frame(width: 62, alignment: .trailing)
                    }
                    .padding(.vertical, 2).padding(.horizontal, 6)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(selection == a.id ? 0.18 : 0)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("\(name(a.type)), \(a.toolCalls) tool calls, \(Format.model(a.model))")
            }
            if shown.count < b.agents.count { Text("The 40 that ran longest are shown.").font(.caption).foregroundStyle(.secondary) }
            HStack(spacing: 14) {
                ForEach(types.filter { t in b.agents.contains { $0.type == t } }, id: \.self) { t in
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2).fill(tint(t)).frame(width: 10, height: 10)
                        Text(name(t))
                    }
                }
            }
            .font(.caption).foregroundStyle(.secondary).padding(.top, 4)
        }
    }
}

/// The agent's own to-do list.
struct TasksPanel: View {
    let tasks: [AgentTask]
    @State private var all = false
    var body: some View {
        let done = tasks.count { $0.state == .done }
        // Long lists open at the step in progress.
        let from = all || tasks.count <= 8 ? 0 : max(0, min((tasks.firstIndex { $0.state != .done } ?? tasks.count) - 2, tasks.count - 8))
        Panel("Tasks", symbol: "checklist") {
            Text("\(done) of \(tasks.count) done").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        } content: {
            ProgressView(value: Double(done), total: Double(max(tasks.count, 1))).tint(Palette.good).accessibilityHidden(true)
            ForEach(all ? tasks[...] : tasks[from..<min(tasks.count, from + 8)]) { t in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: t.state == .done ? "checkmark.circle.fill" : t.state == .active ? "circle.dotted.circle" : "circle")
                        .foregroundStyle(
                            t.state == .done
                                ? AnyShapeStyle(Palette.good) : t.state == .active ? AnyShapeStyle(Palette.blue) : AnyShapeStyle(.tertiary)
                        )
                        .accessibilityLabel(t.state == .done ? "Done" : t.state == .active ? "In progress" : "Not started")
                    Text(t.title).font(.callout).fontWeight(t.state == .active ? .medium : .regular).foregroundStyle(
                        t.state == .done ? .secondary : .primary)
                }
                .accessibilityElement(children: .combine)
            }
            if tasks.count > 8 { Button(all ? "Show Fewer" : "Show All \(tasks.count)") { all.toggle() }.controlSize(.small) }
        }
    }
}
