import AgentMonitorCore
import Charts
import SwiftUI

struct DashboardView: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav
    @AppStorage("dashboardRange") private var range: Range = .week
    @State private var series: [UsagePoint] = []
    @State private var tools: [ToolStat] = []
    @State private var byAgent: [UsageGroup] = []
    @State private var byProject: [UsageGroup] = []
    @State private var hourly: [(Date, Double)] = []
    @State private var activity: [EventRow] = []
    @State private var viewport = CGSize(width: 1800, height: 1000)

    fileprivate static let gap: CGFloat = 16
    private var wide: Bool { viewport.width >= 1440 }
    /// Shown only when there is height to spare; the Activity page has all of it.
    private var showsActivity: Bool { wide && viewport.height >= 1200 }

    var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: Self.gap) {
                VStack(spacing: Self.gap) {
                    DashboardHeader(range: $range)
                    DashboardCards(hourly: hourly)
                    DashboardAgents(columns: viewport.width >= 1700 ? 6 : 3)
                    if wide {
                        HStack(spacing: Self.gap) { flow; usage }
                            .environment(\.panelFills, true)
                            .frame(minHeight: 330, maxHeight: showsActivity ? 420 : .infinity)
                    } else {
                        flow
                        usage
                    }
                    if showsActivity { latest.environment(\.panelFills, true) }
                }
                VStack(spacing: Self.gap) {
                    DashboardSessions()
                    topTools.environment(\.panelFills, true)
                }
                .frame(width: 330)
            }
            .frame(minHeight: max(0, viewport.height - 40), alignment: .top)
            .padding(20)
        }
        .scrollBounceBehavior(.basedOnSize)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { viewport = $0 }
        .task(id: ReloadKey(input: "\(range)\(showsActivity)", revision: model.revision)) {
            let r = range
            // Equal results are not assigned, so nothing is drawn again for them.
            let series = await model.query { try $0.usageSeries(since: r.since, bucket: r.bucket, metric: .cost) } ?? []
            if series != self.series { self.series = series }
            let tools = await model.query { try $0.toolStats(since: r.since) } ?? []
            if tools != self.tools { self.tools = tools }
            let byAgent = await model.query { try $0.usage(since: r.since, by: .client) } ?? []
            if byAgent != self.byAgent { self.byAgent = byAgent }
            let byProject = await model.query { try $0.usage(since: r.since, by: .project) } ?? []
            if byProject != self.byProject { self.byProject = byProject }
            let hourly = await tokensByHour()
            if !hourly.elementsEqual(self.hourly, by: ==) { self.hourly = hourly }
            guard showsActivity else { return }
            let activity: [EventRow] = await model.query { store in
                var f = Store.EventFilter()
                f.kinds = [.prompt, .reply, .tool, .plan, .compaction, .error]
                f.limit = 40
                return try store.events(f)
            } ?? []
            if activity != self.activity { self.activity = activity }
        }
    }

    /// Tokens in each hour since midnight, with quiet hours as zero.
    private func tokensByHour() async -> [(Date, Double)] {
        let midnight = Calendar.current.startOfDay(for: .now)
        let points = await model.query { try $0.usageSeries(since: midnight, bucket: 3600, metric: .total) } ?? []
        let sums = Dictionary(grouping: points) { Int($0.ts.timeIntervalSince(midnight) / 3600) }.mapValues { $0.reduce(0) { $0 + $1.value } }
        return (0...max(0, Int(Date.now.timeIntervalSince(midnight) / 3600))).map { (midnight.addingTimeInterval(Double($0) * 3600), sums[$0] ?? 0) }
    }

    private var usage: some View {
        UsageChartPanel(title: "Usage at API prices, by model", points: series, bucket: range.bucket, metric: .cost) { nav.page = .usage }
    }

    @ViewBuilder private var flow: some View {
        let sources = FlowItem.top(byAgent.map { g in
            let client = AgentClient.allCases.first { $0.name == g.name }
            return FlowItem(name: g.name, value: Double(g.tokens), symbol: client?.symbol ?? "terminal", tint: client?.tint ?? Palette.other)
        })
        // Folders can share a last name, so the ones that do keep their full path.
        let names = Dictionary(grouping: byProject) { ($0.name as NSString).lastPathComponent }
        let targets = FlowItem.top(byProject.map { g in
            let short = (g.name as NSString).lastPathComponent
            return FlowItem(name: g.name == "~" ? "Home folder" : names[short]?.count == 1 ? short : g.name, value: Double(g.tokens), symbol: "folder", tint: Palette.blue)
        })
        if !sources.isEmpty {
            Panel("Where tokens go", symbol: "point.3.connected.trianglepath.dotted") { DetailsLink { nav.page = .usage } } content: {
                FlowDiagram(sources: sources, targets: targets, symbol: "laptopcomputer",
                            title: Format.tokens(byAgent.reduce(0) { $0 + $1.tokens }), detail: "tokens")
                Text("Agents on the left, project folders on the right. Includes context read again from cache on every request.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var latest: some View {
        Panel("Latest activity", symbol: "list.bullet") { DetailsLink { nav.page = .activity } } content: {
            FittedRows(items: activity, rowHeight: 30, minimum: 3) { e in
                Button { nav.open(session: e.session) } label: { ActivityLine(event: e) }.buttonStyle(.plain)
            }
        }
    }

    private var topTools: some View {
        Panel("Most used tools", symbol: "wrench.and.screwdriver") { DetailsLink { nav.page = .tools } } content: {
            let most = Double(tools.first?.calls ?? 1)
            FittedRows(items: Array(tools.prefix(30)), rowHeight: 33, minimum: 8) { t in
                Button { nav.tool = t.name; nav.page = .tools } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(t.shortName).lineLimit(1)
                            Spacer()
                            Text(t.calls.formatted()).monospacedDigit().foregroundStyle(.secondary)
                        }
                        .font(.callout)
                        GeometryReader { g in
                            Capsule().fill(Palette.blue).frame(width: max(2, g.size.width * Double(t.calls) / most))
                        }
                        .frame(height: 3)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// The parts that change every two seconds are views of their own, so the charts beside them are left alone.
private struct DashboardHeader: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav
    @Binding var range: Range

    var body: some View {
        HStack(alignment: .bottom) {
            BrandMark().frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("AI agents on this Mac").font(.headline)
                Text("\(model.live.count) open sessions, \(model.processes.count) processes")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !model.health.isEmpty {
                let score = Health.score(model.health)
                Button { nav.page = .activity } label: { Pill(text: "Health \(score)", tint: HealthLevel.tint(score)) }
                    .buttonStyle(.plain).help("\(HealthLevel.word(score)), over the last 7 days. See what it is made of.").padding(.trailing, 6)
            }
            RangePicker(range: $range)
        }
    }
}

private struct DashboardCards: View {
    @Environment(AppModel.self) private var model
    let hourly: [(Date, Double)]

    var body: some View {
        let now = model.now
        let working = model.live.filter { $0.status == .working }.count
        let billing = model.todayBilling
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: DashboardView.gap), count: 4), spacing: DashboardView.gap) {
            MetricCard(label: "Working", value: "\(working)", detail: "of \(model.live.count) open", tint: Palette.good)
            MetricCard(label: "Tool calls today", value: model.today.toolCalls.formatted(), detail: "\(model.today.toolErrors.formatted()) failed", tint: Palette.blue)
            MetricCard(label: "API charges today", value: Format.cost(billing.api), detail: billing.unknown > 0.005 ? "\(Format.cost(billing.unknown)) not known" : "estimated", tint: Palette.cost)
            MetricCard(label: "Covered by plan", value: Format.cost(billing.subscription), detail: "today, at API prices", tint: Palette.magenta)
            MetricCard(label: "Tokens today", value: Format.tokens(model.today.tokens), detail: "by hour", tint: Palette.tokens, samples: hourly)
            MetricCard(label: "CPU", value: Format.cpu(now.cpu), detail: "of one core, last hour", tint: Palette.cpu, samples: model.recent.map { ($0.ts, $0.cpu) })
            MetricCard(label: "Memory", value: Format.bytes(UInt64(now.memory)), detail: "last hour", tint: Palette.memory, samples: model.recent.map { ($0.ts, $0.memory) })
            MetricCard(label: "Power", value: Format.watts(now.watts), detail: "CPU energy, last hour", tint: Palette.power, samples: model.recent.map { ($0.ts, $0.watts) })
        }
    }
}

private struct DashboardAgents: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav
    let columns: Int

    var body: some View {
        // One scale for every tile, so their lines can be compared.
        let peak = model.byClient.values.joined().map(\.cpu).max() ?? 0
        return Panel("Agents", symbol: "terminal") {
            Text("CPU over the last 5 minutes, same scale").font(.caption).foregroundStyle(.secondary)
            DetailsLink { nav.page = .processes }
        } content: {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns), spacing: 10) {
                // Codex takes a place only once it is in use, so six tiles still fit the page.
                ForEach(AgentClient.allCases.filter { c in c != .codex || model.byClient[c] != nil || model.sessions.contains { $0.client == c } }) { c in
                    AgentTile(client: c, processes: model.processes.filter { $0.client == c }, open: model.live.filter { $0.client == c },
                              samples: model.byClient[c] ?? [], top: max(20, peak * 1.1))
                }
            }
        }
    }
}

private struct DashboardSessions: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav

    var body: some View {
        Panel("Open sessions", symbol: "bolt.horizontal") { DetailsLink { nav.page = .sessions } } content: {
            if model.live.isEmpty { Text("No agent sessions are running.").foregroundStyle(.secondary) }
            ForEach(model.live.prefix(8)) { s in
                Button { nav.open(session: s.id) } label: { SessionLine(session: s) }.buttonStyle(.plain)
            }
        }
    }
}

struct UsageChartPanel: View {
    let title: String
    let points: [UsagePoint]
    let bucket: TimeInterval
    let metric: Store.UsageMetric
    var details: (() -> Void)?

    @Environment(AppModel.self) private var model
    @Environment(\.panelFills) private var fills

    private struct Block: Identifiable {
        var id: String { "\(ts.timeIntervalSince1970)-\(slot)" }
        var ts: Date, slot: Int, from: Double, to: Double
    }

    private func label(_ v: Double) -> String { metric == .cost ? Format.cost(v) : Format.tokens(Int(v)) }
    private func slot(_ m: String) -> Int { model.colorSlots.firstIndex(of: m) ?? Palette.series.count }
    private var unit: Calendar.Component { bucket < 86400 ? .hour : .day }

    /// Stacked in palette order, which is what keeps touching colours distinct.
    private var blocks: [Block] {
        let calendar = Calendar.current
        let columns = Dictionary(grouping: points) { calendar.dateInterval(of: unit, for: $0.ts)?.start ?? $0.ts }
        return columns.flatMap { ts, ps in
            var base = 0.0
            return Dictionary(grouping: ps) { slot($0.series) }.sorted { $0.key < $1.key }.map { s, ps in
                let from = base
                base += ps.reduce(0) { $0 + $1.value }
                return Block(ts: ts, slot: s, from: from, to: base)
            }
        }
    }

    private var legend: [(slot: Int, name: String, value: Double)] {
        Dictionary(grouping: points) { slot($0.series) }.sorted { $0.key < $1.key }.map { s, ps in
            let names = Set(ps.map(\.series))
            return (s, s < Palette.series.count ? Format.model(names.first ?? "") : names.count == 1 ? Format.model(names.first ?? "") : "\(names.count) others",
                    ps.reduce(0) { $0 + $1.value })
        }
    }

    var body: some View {
        Panel(title, symbol: "chart.bar") {
            Text(label(points.reduce(0) { $0 + $1.value })).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            if let details { DetailsLink(action: details) }
        } content: {
            if points.isEmpty {
                ContentUnavailableView("No usage in this range", systemImage: "chart.bar").frame(maxWidth: .infinity, minHeight: 200, maxHeight: fills ? .infinity : 200)
            } else {
                let blocks = blocks
                let columns = Set(blocks.map(\.ts)).count
                let top = blocks.map(\.to).max() ?? 1
                let width: MarkDimension = columns > 14 ? .ratio(0.6) : .fixed(24)
                Chart {
                    ForEach(blocks) { b in
                        BarMark(x: .value("Time", b.ts, unit: unit), yStart: .value("From", b.from), yEnd: .value(metric.rawValue, b.to), width: width)
                            .foregroundStyle(Palette.color(slot: b.slot))
                    }
                    // A thin gap between touching blocks, unless a block is too small to spare it.
                    ForEach(blocks.filter { $0.from > 0 && $0.to - $0.from > top * 0.02 }) { b in
                        RectangleMark(x: .value("Time", b.ts, unit: unit), y: .value("Gap", b.from), width: width, height: .fixed(2))
                            .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                    }
                }
                .chartXAxis { AxisMarks { _ in AxisValueLabel() } }
                .chartYAxis {
                    AxisMarks { v in
                        AxisGridLine().foregroundStyle(Palette.gridline)
                        AxisValueLabel { if let d = v.as(Double.self) { Text(metric == .cost ? d.formatted(.currency(code: "USD").precision(.fractionLength(d < 10 && d != d.rounded() ? 2 : 0))) : label(d)) } }
                    }
                }
                .frame(minHeight: fills ? 150 : 220, maxHeight: fills ? .infinity : 220)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), alignment: .leading)], alignment: .leading, spacing: 5) {
                    ForEach(legend, id: \.slot) { l in
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 2).fill(Palette.color(slot: l.slot)).frame(width: 10, height: 10)
                            Text(l.name).lineLimit(1)
                            Text(label(l.value)).monospacedDigit().foregroundStyle(.secondary)
                        }
                        .font(.caption)
                    }
                }
            }
        }
    }
}

/// A session in a list: who, what, how full.
struct SessionLine: View {
    @Environment(AppModel.self) private var model
    let session: SessionRow
    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: session.client.symbol).foregroundStyle(session.client.tint).frame(width: 16)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(session.title).font(.callout.weight(.medium)).lineLimit(1)
                    Spacer(minLength: 6)
                    if session.status != .ended { StatusPill(session: session) }
                }
                HStack(spacing: 4) {
                    Text("\(model.machineName(session).map { $0 + " · " } ?? "")\(session.project) · \(Format.model(session.model))").lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    if session.contextTokens > 0 { Text("\(Format.tokens(session.contextTokens)) context").fixedSize() }
                }
                .font(.caption).foregroundStyle(.secondary)
                ContextBar(session: session)
            }
        }
        .contentShape(Rectangle())
    }
}

struct MenuPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav
    @Environment(\.openWindow) private var openWindow

    private func show() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                MetricCard(label: "API today", value: Format.cost(model.todayBilling.api), detail: "", tint: Palette.cost)
                MetricCard(label: "Plan today", value: Format.cost(model.todayBilling.subscription), tint: Palette.magenta)
                MetricCard(label: "CPU", value: Format.cpu(model.now.cpu), tint: Palette.cpu)
                MetricCard(label: "Memory", value: Format.bytes(UInt64(model.now.memory)), tint: Palette.memory)
            }
            .fixedSize(horizontal: false, vertical: true)
            if model.live.isEmpty { Text("No agent sessions are running.").foregroundStyle(.secondary) }
            ForEach(model.live.prefix(6)) { s in
                Button { nav.open(session: s.id); show() } label: { SessionLine(session: s) }.buttonStyle(.plain)
            }
            Divider()
            HStack {
                Button("Open Agent Monitor", action: show)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(14).frame(width: 440)
        .task { await model.run() }
    }
}
