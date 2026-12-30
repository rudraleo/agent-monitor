import AgentMonitorCore
import SwiftUI

struct DashboardView: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav
    @AppStorage("dashboardRange") private var range: Range = .week
    @State private var series: [UsagePoint] = []
    @State private var tools: [ToolStat] = []
    @State private var byAgent: [UsageGroup] = []
    @State private var byProject: [UsageGroup] = []
    @State private var tokens: [TokenBucket] = []
    @State private var resources: [ResourceSample] = []
    /// The range the loaded figures belong to.
    @State private var loaded = Range.week
    @State private var from = Date.distantPast
    @State private var minute = 0
    @State private var activity: [EventRow] = []
    @State private var viewport = CGSize(width: 1800, height: 1000)

    fileprivate static let gap: CGFloat = 16
    private var wide: Bool { viewport.width >= 1440 }
    /// Shown only when there is height to spare; the Activity page has all of it.
    private var showsActivity: Bool { wide && viewport.height >= 1210 }

    /// Height left once every widget has its usual size, shared by the two rows of small charts.
    private var spare: CGFloat { showsActivity ? ((viewport.height - 1210) / 2).rounded() : 0 }

    var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: Self.gap) {
                VStack(spacing: Self.gap) {
                    DashboardHeader(range: $range)
                    DashboardCards(range: loaded, tokens: tokens, resources: resources, chartHeight: min(200, 40 + spare))
                    DashboardAgents(columns: wide ? 6 : 3, chartHeight: min(160, 32 + spare))
                    if series.isEmpty, byAgent.isEmpty {
                        Text("No usage in this range.").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 80)
                    } else if wide {
                        HStack(spacing: Self.gap) {
                            flow
                            usage
                        }
                        .environment(\.panelFills, true)
                        .frame(minHeight: 330, maxHeight: showsActivity ? 420 : .infinity)
                        .layoutPriority(1)
                    } else {
                        flow
                        usage
                    }
                    // A few rows, and more only once the charts are as tall as is useful.
                    if showsActivity, !activity.isEmpty {
                        latest.environment(\.panelFills, true).frame(minHeight: 240, maxHeight: .infinity)
                    }
                }
                if !model.live.isEmpty || !tools.isEmpty {
                    VStack(spacing: Self.gap) {
                        if !model.live.isEmpty { DashboardSessions() }
                        if !tools.isEmpty { topTools.environment(\.panelFills, true) }
                    }
                    .frame(width: 330)
                }
            }
            .frame(minHeight: max(0, viewport.height - 40), alignment: .top)
            .padding(20)
        }
        .scrollBounceBehavior(.basedOnSize)
        .orNothingYet(model.isEmpty)
        .onGeometryChange(for: CGSize.self) {
            $0.size
        } action: {
            viewport = $0
        }
        .task(id: range) { await followResources() }
        .task(id: ReloadKey(input: "\(range)\(showsActivity)\(minute)", revision: model.revision)) {
            let r = range
            // Equal results are not assigned, so nothing is drawn again for them.
            let since = r.since
            let series = await model.query { try $0.usageSeries(since: since, bucket: r.bucket, metric: .cost) } ?? []
            let tokens =
                await model.query {
                    Self.buckets(try $0.usageSeries(since: since, bucket: r.bucket, metric: .total), since: since, size: r.bucket)
                } ?? []
            guard !Task.isCancelled else { return }
            if series != self.series { self.series = series }
            if tokens != self.tokens { self.tokens = tokens }
            if loaded != r { loaded = r }
            // The axis only moves on when a new bucket starts.
            let start = Axis.buckets(from: since, to: since, size: r.bucket).first?.start ?? since
            if r == .all { if from != since { from = since } } else if start != from { from = start }
            let tools = await model.query { try $0.toolStats(since: r.since) } ?? []
            if tools != self.tools { self.tools = tools }
            let byAgent = await model.query { try $0.usage(since: r.since, by: .client) } ?? []
            if byAgent != self.byAgent { self.byAgent = byAgent }
            let byProject = await model.query { try $0.usage(since: r.since, by: .project) } ?? []
            if byProject != self.byProject { self.byProject = byProject }
            guard showsActivity else { return }
            let activity: [EventRow] =
                await model.query { store in
                    var f = Store.EventFilter()
                    f.kinds = [.prompt, .reply, .tool, .plan, .compaction, .error]
                    f.limit = 40
                    return try store.events(f)
                } ?? []
            if activity != self.activity { self.activity = activity }
        }
    }

    /// Tokens in each bucket of the range, with quiet ones as zero.
    nonisolated private static func buckets(_ points: [UsagePoint], since: Date, size: TimeInterval) -> [TokenBucket] {
        guard let first = points.map(\.ts).min() else { return [] }
        let all = Axis.buckets(from: since == .distantPast ? first : since, to: .now, size: size)
        var sums = Array(repeating: 0.0, count: all.count)
        for p in points { if let i = Axis.index(of: p.ts.addingTimeInterval(size / 2), in: all) { sums[i] += p.value } }
        return zip(all, sums).map { TokenBucket(start: $0.start, tokens: $1) }
    }

    /// CPU, memory and power over the range, read again as often as one point of the line lasts.
    private func followResources() async {
        let r = range
        while !Task.isCancelled {
            let since = r.since
            // The last hour is already in memory, and grows with every reading.
            let rows = r == .hour ? [] : await model.query { try $0.samples(key: "all", since: since) } ?? []
            guard !Task.isCancelled else { return }
            if rows != resources { resources = rows }
            try? await Task.sleep(for: .seconds(r == .hour || r == .day ? 60 : 300))
            guard !Task.isCancelled else { return }
            minute += 1
        }
    }

    @ViewBuilder private var usage: some View {
        if !series.isEmpty {
            UsageChartPanel(title: "Usage at API prices, by model", points: series, from: from, bucket: loaded.bucket, metric: .cost) {
                nav.page = .usage
            }
        }
    }

    @ViewBuilder private var flow: some View {
        let sources = FlowItem.top(
            byAgent.map { g in
                let client = AgentClient.allCases.first { $0.name == g.name }
                return FlowItem(
                    name: g.name, value: Double(g.tokens), symbol: client?.symbol ?? "terminal", tint: client?.tint ?? Palette.other)
            })
        // Folders can share a last name, so the ones that do keep their full path.
        let names = Dictionary(grouping: byProject) { ($0.name as NSString).lastPathComponent }
        let targets = FlowItem.top(
            byProject.map { g in
                let short = (g.name as NSString).lastPathComponent
                return FlowItem(
                    name: g.name == "~" ? "Home folder" : names[short]?.count == 1 ? short : g.name, value: Double(g.tokens),
                    symbol: "folder", tint: Palette.blue)
            })
        if !sources.isEmpty {
            Panel("Where tokens go", symbol: "point.3.connected.trianglepath.dotted") {
                DetailsLink { nav.page = .usage }
            } content: {
                FlowDiagram(
                    sources: sources, targets: targets, symbol: "laptopcomputer",
                    title: Format.tokens(byAgent.reduce(0) { $0 + $1.tokens }), detail: "tokens")
                Text("Agents on the left, project folders on the right. Includes context read again from cache on every request.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var latest: some View {
        Panel("Latest activity", symbol: "list.bullet") {
            DetailsLink { nav.page = .activity }
        } content: {
            FittedRows(items: activity, rowHeight: 30, minimum: 3) { e in
                Button {
                    nav.open(session: e.session)
                } label: {
                    ActivityLine(event: e)
                }.buttonStyle(.plain)
            }
        }
    }

    private var topTools: some View {
        Panel("Most used tools", symbol: "wrench.and.screwdriver") {
            DetailsLink { nav.page = .tools }
        } content: {
            let most = Double(tools.first?.calls ?? 1)
            FittedRows(items: Array(tools.prefix(30)), rowHeight: 33, minimum: 8) { t in
                Button {
                    nav.tool = t.name
                    nav.page = .tools
                } label: {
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

private struct TokenBucket: Equatable, Sendable { var start: Date, tokens: Double }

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
                Button {
                    nav.page = .activity
                } label: {
                    Pill(text: "Health \(score)", tint: HealthLevel.tint(score))
                }
                .buttonStyle(.plain).help("\(HealthLevel.word(score)), over the last 7 days. See what it is made of.").padding(.trailing, 6)
            }
            RangePicker(range: $range)
        }
    }
}

private struct DashboardCards: View {
    @Environment(AppModel.self) private var model
    let range: Range
    let tokens: [TokenBucket]
    let resources: [ResourceSample]
    let chartHeight: CGFloat

    var body: some View {
        let now = model.now
        let working = model.live.filter { $0.status == .working }.count
        let billing = model.todayBilling
        let resources = range == .hour ? model.recent : resources
        // Nobody signed in to a plan needs to see that it covered nothing.
        let hasPlan = billing.subscription > 0 || model.account?.isSubscription == true
        return VStack(spacing: DashboardView.gap) {
            HStack(spacing: DashboardView.gap) {
                MetricCard(label: "Working", value: "\(working)", detail: "of \(model.live.count) open", tint: Palette.good)
                MetricCard(
                    label: "Tool calls today", value: model.today.toolCalls.formatted(),
                    detail: "\(model.today.toolErrors.formatted()) failed", tint: Palette.blue)
                MetricCard(
                    label: "API charges today", value: Format.cost(billing.api),
                    detail: billing.unknown > 0.005 ? "\(Format.cost(billing.unknown)) not known" : "estimated", tint: Palette.cost)
                if hasPlan {
                    MetricCard(
                        label: "Covered by plan", value: Format.cost(billing.subscription), detail: "today, at API prices",
                        tint: Palette.magenta)
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: DashboardView.gap), count: 4), spacing: DashboardView.gap) {
                MetricCard(
                    label: "Tokens", value: Format.tokens(Int(tokens.reduce(0) { $0 + $1.tokens })), detail: range.phrase,
                    tint: Palette.tokens,
                    chart: TrendChart(
                        times: tokens.map(\.start.timeIntervalSince1970), values: tokens.map(\.tokens), measure: .tokens,
                        tint: Palette.tokens, height: chartHeight, bucket: range.bucket))
                MetricCard(
                    label: "CPU", value: Format.cpu(now.cpu), detail: "of one core, now", tint: Palette.cpu,
                    chart: TrendChart(samples: resources, \.cpu, measure: .cpu, tint: Palette.cpu, height: chartHeight))
                MetricCard(
                    label: "Memory", value: Format.bytes(UInt64(now.memory)), detail: "now", tint: Palette.memory,
                    chart: TrendChart(samples: resources, \.memory, measure: .memory, tint: Palette.memory, height: chartHeight))
                MetricCard(
                    label: "Power", value: Format.watts(now.watts), detail: "CPU energy, now", tint: Palette.power,
                    chart: TrendChart(samples: resources, \.watts, measure: .power, tint: Palette.power, height: chartHeight))
            }
        }
    }
}

private struct DashboardAgents: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav
    let columns: Int
    let chartHeight: CGFloat

    var body: some View {
        // One scale for every tile, so their lines can be compared.
        let peak = model.byClient.values.joined().map(\.cpu).max() ?? 0
        // Only those with something to show: running now, or with an open session.
        let shown = AgentClient.allCases.filter { c in model.processes.contains { $0.client == c } || model.live.contains { $0.client == c }
        }
        if !shown.isEmpty { panel(shown, peak) }
    }

    private func panel(_ shown: [AgentClient], _ peak: Double) -> some View {
        Panel("Agents", symbol: "terminal") {
            Text("CPU over the last 5 minutes, same scale").font(.caption).foregroundStyle(.secondary)
            DetailsLink { nav.page = .processes }
        } content: {
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: min(columns, max(shown.count, columns == 3 ? 1 : 3))),
                spacing: 10
            ) {
                ForEach(shown) { c in
                    AgentTile(
                        client: c, processes: model.processes.filter { $0.client == c }, open: model.live.filter { $0.client == c },
                        samples: model.byClient[c] ?? [], top: max(20, peak * 1.1), chartHeight: chartHeight)
                }
            }
        }
    }
}

private struct DashboardSessions: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav

    var body: some View {
        Panel("Open sessions", symbol: "bolt.horizontal") {
            DetailsLink { nav.page = .sessions }
        } content: {
            if model.live.isEmpty { Text("No agent sessions are running.").foregroundStyle(.secondary) }
            ForEach(model.live.prefix(8)) { s in
                Button {
                    nav.open(session: s.id)
                } label: {
                    SessionLine(session: s)
                }.buttonStyle(.plain)
            }
        }
    }
}

/// A session in a list: who, what, how full.
struct SessionLine: View {
    @Environment(AppModel.self) private var model
    let session: SessionRow
    /// Elsewhere there is little room, so the agent is only named there if its version is old.
    var namesAgent = false
    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            AgentIcon(client: session.client)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if session.mark.pinned {
                        Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("Pinned")
                    }
                    Text(session.title).font(.callout.weight(.medium)).lineLimit(1)
                    Spacer(minLength: 6)
                    if session.status != .ended { StatusPill(session: session) }
                }
                HStack(spacing: 4) {
                    Text(
                        "\(session.inBackground ? "In background · " : "")\(model.machineName(session).map { $0 + " · " } ?? "")\(session.project)\(["", "HEAD"].contains(session.branch) ? "" : " (\(session.branch))") · \(Format.model(session.model))"
                    ).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    if session.contextTokens > 0 { Text("\(Format.tokens(session.contextTokens)) context").fixedSize() }
                }
                .font(.caption).foregroundStyle(.secondary)
                if namesAgent || model.newerVersion(than: session) != nil {
                    AgentVersionLabel(session: session).font(.caption).foregroundStyle(.secondary)
                }
                if !session.mark.tags.isEmpty { TagRow(tags: session.mark.tags) }
                ContextBar(session: session)
            }
        }
        .contentShape(Rectangle())
    }
}

struct MenuPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav
    private func show() { nav.showMain() }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            NeedsYouList()
            HStack(spacing: 10) {
                MetricCard(label: "API today", value: Format.cost(model.todayBilling.api), detail: "", tint: Palette.cost)
                if model.todayBilling.subscription > 0 || model.account?.isSubscription == true {
                    MetricCard(label: "Plan today", value: Format.cost(model.todayBilling.subscription), tint: Palette.magenta)
                }
                MetricCard(label: "CPU", value: Format.cpu(model.now.cpu), tint: Palette.cpu)
                MetricCard(label: "Memory", value: Format.bytes(UInt64(model.now.memory)), tint: Palette.memory)
            }
            .fixedSize(horizontal: false, vertical: true)
            ForEach(model.budgets.filter { $0.isOver || $0.willGoOver }.prefix(2)) { BudgetLine(state: $0) }
            ForEach(model.limits.filter { $0.used >= 75 || $0.runsOut != nil }.prefix(3)) { LimitLine(limit: $0) }
            if model.live.isEmpty { Text("No agent sessions are running.").foregroundStyle(.secondary) }
            ForEach(model.live.filter { $0.status != .needsYou }.prefix(6)) { s in
                Button {
                    nav.open(session: s.id)
                    show()
                } label: {
                    SessionLine(session: s)
                }.buttonStyle(.plain)
            }
            Divider()
            HStack {
                Button("Open Agent Monitor", action: show)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(14).frame(width: 440)
        .task {
            Appearance.applySaved()
            await model.run()
        }
    }
}
