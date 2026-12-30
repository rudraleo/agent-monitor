import AgentMonitorCore
import SwiftUI

/// The event list used for conversations, tool history and the live feed.
struct EventFeed: View {
    @Environment(AppModel.self) private var model
    var session: String?
    var agent: String?
    var tool: String?
    var kinds: Set<EventKind> = []
    var newestLast = false
    var showsSession = false

    @State private var events: [EventRow] = []
    @State private var search = ""
    @State private var errorsOnly = false
    @State private var paused = false
    @State private var kind: EventKind?
    @State private var limit = 200
    @State private var expanded: Set<Int64> = []

    private var filter: Store.EventFilter {
        var f = Store.EventFilter()
        f.session = session
        f.agent = agent
        f.tool = tool
        f.kinds = kind.map { [$0] } ?? kinds
        f.errorsOnly = errorsOnly
        f.search = search
        f.limit = limit
        return f
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Search text", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                if kinds.isEmpty {
                    Picker("Kind", selection: $kind) {
                        Text("Everything").tag(EventKind?.none)
                        ForEach(EventKind.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
                    }
                    .labelsHidden().fixedSize()
                }
                Toggle("Failures only", isOn: $errorsOnly).toggleStyle(.checkbox)
                Spacer()
                Button(paused ? "Resume" : "Pause", systemImage: paused ? "play.fill" : "pause.fill") { paused.toggle() }
                    .help("Stop or restart live updates to this list")
            }
            .controlSize(.small)
            if events.isEmpty {
                ContentUnavailableView("Nothing here", systemImage: "tray", description: Text("No activity matches."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if newestLast { more }
                        ForEach(events) { e in
                            EventCell(event: e, showsSession: showsSession, expanded: expanded.contains(e.id)) {
                                if expanded.remove(e.id) == nil { expanded.insert(e.id) }
                            }
                        }
                        if !newestLast { more }
                    }
                    .padding(.trailing, 6)
                }
                .defaultScrollAnchor(newestLast ? .bottom : .top)
            }
        }
        .task(id: ReloadKey(input: filter, revision: paused ? -1 : model.revision)) {
            let f = filter
            let rows = await model.query { try $0.events(f) } ?? []
            if !Task.isCancelled { events = newestLast ? rows.reversed() : rows }
        }
    }

    @ViewBuilder private var more: some View {
        if events.count == limit {
            Button("Show earlier activity") { limit += 400 }.controlSize(.small).frame(maxWidth: .infinity)
        }
    }
}

struct EventCell: View {
    @Environment(Navigation.self) private var nav
    @Environment(AppModel.self) private var model
    let event: EventRow
    let showsSession: Bool
    let expanded: Bool
    let toggle: () -> Void
    @State private var detail: EventDetail?

    private var isProse: Bool { [.prompt, .reply, .plan].contains(event.kind) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: toggle) { heading }.buttonStyle(.plain)
            if expanded {
                full
            } else if let x = event.excerpt {
                Text(x).font(.callout).foregroundStyle(.secondary).lineLimit(4)
            } else if isProse, !showsSession, event.preview != event.title {
                Text(MarkdownView.inline(event.preview)).font(.callout).foregroundStyle(.secondary).lineLimit(8)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8).fill(
                event.kind == .prompt ? AnyShapeStyle(Palette.blue.opacity(0.12)) : AnyShapeStyle(.quaternary.opacity(0.25)))
        )
        .task(id: expanded) {
            guard expanded, detail == nil else { return }
            let e = event
            detail = await model.query { $0.detail(e) }
        }
    }

    private var heading: some View {
        HStack(spacing: 8) {
            Image(systemName: event.kind.symbol).foregroundStyle(event.kind.tint).frame(width: 16)
            if event.kind == .tool { Text(ToolName.short(event.tool)).fontWeight(.semibold).fixedSize() }
            Text(event.title.isEmpty ? event.kind.label : event.title).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 8)
            if showsSession {
                Text(event.sessionTitle).font(.caption).foregroundStyle(event.client.tint).lineLimit(1).frame(
                    maxWidth: 200, alignment: .trailing)
            }
            if event.status == "error" { Pill(text: "Failed", tint: Palette.critical) }
            if event.status == "running" {
                // An unanswered call is only still running if its session is.
                let active = model.live.contains { $0.id == event.session && $0.status == .working }
                Pill(text: active ? "Running" : "No result", tint: active ? Palette.good : .secondary)
            }
            if let ms = event.durationMS { Text(Format.ms(Double(ms))).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
            Text(event.ts, format: .dateTime.month().day().hour().minute().second()).font(.caption.monospacedDigit()).foregroundStyle(
                .tertiary)
            Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption2).foregroundStyle(.tertiary)
        }
        .font(.callout)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var full: some View {
        let input = detail?.input ?? event.preview
        let output = detail?.output ?? event.result
        if isProse || event.kind == .thinking {
            MarkdownView(input)
        } else {
            block(event.kind == .tool ? "Input" : "Details", input)
        }
        if !output.isEmpty { block("Result", output) }
        HStack {
            if !event.decision.isEmpty { Text("Permission: \(event.decision)") }
            if let server = ToolName.server(event.tool) { Text("MCP server: \(server)") }
            if detail?.isComplete == false {
                Text("Only a shortened copy is left. The agent removed its record, or saved conversations were off.")
            }
            Spacer()
            if showsSession { Button("Open session") { nav.open(session: event.session) }.controlSize(.small) }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    private func block(_ label: String, _ text: String) -> some View {
        // Very long output slows text layout, so show the start and offer the rest by copy.
        let cap = 20_000
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                CardLabel(text: label)
                Spacer()
                Button("Copy", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .labelStyle(.iconOnly).buttonStyle(.plain).help("Copy all")
            }
            ScrollView {
                Text(text.count > cap ? text.prefix(cap) + "\n… \(text.count - cap) more characters. Copy to see all." : text)
                    .font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 260)
        }
        .padding(8).background(RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.18)))
    }
}

struct ActivityView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("activityOverview") private var overview = true
    @AppStorage("activityRange") private var range: Range = .month
    @State private var hours: [BusyHour] = []

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Button(overview ? "Hide Overview" : "Show Overview", systemImage: overview ? "chevron.down" : "chevron.right") {
                    overview.toggle()
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                if overview { RangePicker(range: $range) }
            }
            if overview {
                HStack(alignment: .top, spacing: 14) {
                    BusyHoursPanel(hours: hours)
                    HealthPanel(checks: model.health).frame(width: 330)
                }
                .environment(\.panelFills, true).fixedSize(horizontal: false, vertical: true)
            }
            EventFeed(showsSession: true)
        }
        .padding(16)
        .orNothingYet(model.sessions.isEmpty)
        .task(id: ReloadKey(input: range, revision: model.revision)) {
            let r = range
            hours = await model.query { try $0.busyHours(since: r.since) } ?? []
        }
    }
}

struct ToolTable: View {
    let stats: [ToolStat]
    @Binding var selection: String?
    @State private var order = [KeyPathComparator(\ToolStat.calls, order: .reverse)]

    var body: some View {
        Table(stats.sorted(using: order), selection: $selection, sortOrder: $order) {
            TableColumn("Tool", value: \.shortName) { Text($0.shortName).help($0.name) }.width(min: 160)
            TableColumn("Source", value: \.server) { Text($0.server).foregroundStyle(.secondary) }.width(min: 100)
            TableColumn("Calls", value: \.calls) { Text($0.calls.formatted()).monospacedDigit() }.width(70)
            TableColumn("Failed", value: \.errors) { t in
                Text(t.errors.formatted()).monospacedDigit().foregroundStyle(t.errors > 0 ? .primary : .secondary)
            }.width(60)
            TableColumn("Average", value: \.averageMS) { Text(Format.ms($0.averageMS)).monospacedDigit() }.width(80)
            TableColumn("Longest", value: \.maxMS) { Text(Format.ms($0.maxMS)).monospacedDigit() }.width(80)
            TableColumn("Total time", value: \.totalMS) { Text(Format.ms($0.totalMS)).monospacedDigit() }.width(90)
        }
        .scrollContentBackground(.hidden)
    }
}

struct ToolsView: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav
    @AppStorage("toolsRange") private var range: Range = .week
    @State private var stats: [ToolStat] = []
    enum Below: String { case calls, order, risky }
    @AppStorage("toolsBelow") private var below = Below.calls

    var body: some View {
        @Bindable var nav = nav
        VStack(spacing: 12) {
            HStack {
                let calls = stats.reduce(0) { $0 + $1.calls }
                Text("\(stats.count) tools, \(Format.calls(calls)), \(stats.reduce(0) { $0 + $1.errors }.formatted()) failed")
                    .foregroundStyle(.secondary)
                Spacer()
                RangePicker(range: $range)
            }
            VSplitView {
                ToolTable(stats: stats, selection: $nav.tool).frame(minHeight: 200)
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Below", selection: $below) {
                        Text("Calls").tag(Below.calls)
                        Text("What comes before and after").tag(Below.order)
                        Text("Risky actions").tag(Below.risky)
                    }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                    if below == .risky {
                        RisksView(since: range.since)
                    } else if below == .order, let tool = nav.tool ?? stats.first?.name {
                        ToolOrderView(tool: tool, since: range.since)
                    } else {
                        EventFeed(tool: nav.tool, kinds: [.tool], showsSession: true).id(nav.tool)
                    }
                }
                .padding(.top, 10).frame(minHeight: 200)
            }
        }
        .padding(16)
        .orNothingYet(model.sessions.isEmpty)
        .task(id: ReloadKey(input: range, revision: model.revision)) {
            let r = range
            stats = await model.query { try $0.toolStats(since: r.since) } ?? []
        }
    }
}

struct UsageView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("usageRange") private var range: Range = .month
    @AppStorage("usageMetric") private var metric: Store.UsageMetric = .cost
    @AppStorage("usageGroup") private var group: Store.Grouping = .model
    @State private var series: [UsagePoint] = []
    @State private var rows: [UsageGroup] = []
    @State private var split = BillingSplit()
    @State private var drivers: [CostDriver] = []
    @State private var prompts: [PromptCost] = []
    @State private var addons: [AddonCost] = []
    // The range the loaded figures belong to.
    @State private var from = Date.distantPast
    @State private var bucket = 86400.0

    private struct Key: Equatable {
        var r: Range
        var m: Store.UsageMetric
        var g: Store.Grouping
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                HStack {
                    Picker("Measure", selection: $metric) { ForEach(Store.UsageMetric.allCases, id: \.self) { Text($0.rawValue) } }
                        .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                    Spacer()
                    ExportButton(report: "usage") {
                        ["since": range.since, "by": group == .client ? "agent" : group.rawValue.lowercased()]
                    }
                    RangePicker(range: $range)
                }
                BillingPanel(split: split)
                HStack(alignment: .top, spacing: 14) {
                    BudgetsPanel()
                    LimitsPanel()
                }
                if !drivers.isEmpty { CostDriversPanel(drivers: drivers) }
                if !prompts.isEmpty || !addons.isEmpty {
                    HStack(alignment: .top, spacing: 14) {
                        if !prompts.isEmpty { PromptsPanel(prompts: prompts) }
                        if !addons.isEmpty { AddonsPanel(addons: addons).frame(maxWidth: prompts.isEmpty ? .infinity : 420) }
                    }
                }
                if series.isEmpty {
                    Text("No usage in this range.").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 60)
                } else {
                    UsageChartPanel(
                        title: metric == .cost ? "Usage at API prices, by model" : "\(metric.rawValue) by model", points: series,
                        from: from, bucket: bucket, metric: metric)
                }
                HStack {
                    Picker("Group by", selection: $group) { ForEach(Store.Grouping.allCases, id: \.self) { Text($0.rawValue) } }
                        .pickerStyle(.segmented).fixedSize()
                    Spacer()
                    Text("Costs are API list prices, or what the agent recorded. A subscription does not bill them.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Table(rows) {
                    TableColumn(group.rawValue) { Text($0.name).help($0.name) }.width(min: 200)
                    TableColumn("Requests") { Text($0.requests.formatted()).monospacedDigit() }
                    TableColumn("New input") { Text(Format.tokens($0.input)).monospacedDigit() }
                    TableColumn("Cache written") { Text(Format.tokens($0.cacheWrite)).monospacedDigit() }
                    TableColumn("Cache read") { Text(Format.tokens($0.cacheRead)).monospacedDigit() }
                    TableColumn("Output") { Text(Format.tokens($0.output)).monospacedDigit() }
                    TableColumn("Cost") { Text(Format.cost($0.cost)).monospacedDigit() }
                }
                .scrollContentBackground(.hidden)
                // As tall as its rows, so the page scrolls and not the table. Many branches scroll inside it.
                .frame(height: CGFloat(min(max(rows.count, 1), 20)) * 28 + 36)
                .scrollDisabled(rows.count <= 20)
            }
            .padding(16)
        }
        .orNothingYet(model.sessions.isEmpty)
        .task(id: ReloadKey(input: Key(r: range, m: metric, g: group), revision: model.revision)) {
            let (r, m, g) = (range, metric, group)
            let since = r.since
            let loaded = await model.query { try $0.usageSeries(since: since, bucket: r.bucket, metric: m) } ?? []
            (series, from, bucket) = (loaded, since, r.bucket)
            rows = await model.query { try $0.usage(since: r.since, by: g) } ?? []
            drivers = await model.query { try $0.costDrivers(since: since) } ?? []
            prompts = await model.query { try $0.prompts(since: since, limit: 6).filter { ($0.cost ?? 0) >= 0.01 } } ?? []
            addons = await model.query { try $0.addons(since: since) } ?? []
            let planSince = model.account?.assumedFrom
            split = await model.query { try $0.billing(since: r.since, planSince: planSince) } ?? BillingSplit()
        }
    }
}

struct ProcessesView: View {
    @Environment(AppModel.self) private var model

    struct Node: Identifiable {
        var id: String, name: String, role: String, pid: String
        var cpu: Double, memory: UInt64, watts: Double, threads: Int
        var client: AgentClient
        var children: [Node]?
    }

    private var nodes: [Node] {
        let titles = Dictionary(model.sessions.map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
        return Dictionary(grouping: model.processes, by: \.root).compactMap { root, ps -> Node? in
            guard let head = ps.first(where: { $0.pid == root }) ?? ps.first else { return nil }
            let kids = ps.sorted { ($0.memory, $0.pid) > ($1.memory, $1.pid) }.map {
                Node(
                    id: "\($0.pid)", name: $0.name, role: $0.role, pid: String($0.pid), cpu: $0.cpu, memory: $0.memory, watts: $0.watts,
                    threads: $0.threads, client: $0.client)
            }
            let title = head.session.flatMap { titles[$0] }
            return Node(
                id: "root-\(root)", name: title.map { "\(head.client.name): \($0)" } ?? head.client.name,
                role: ps.count == 1 ? "1 process" : "\(ps.count) processes",
                pid: String(root), cpu: ps.reduce(0) { $0 + $1.cpu }, memory: ps.reduce(0) { $0 + $1.memory },
                watts: ps.reduce(0) { $0 + $1.watts }, threads: ps.reduce(0) { $0 + $1.threads }, client: head.client, children: kids)
        }
        .sorted { ($0.memory, $0.id) > ($1.memory, $1.id) }
    }

    var body: some View {
        Table(nodes, children: \.children) {
            TableColumn("Agent") { n in
                HStack {
                    if n.children != nil { Image(systemName: n.client.symbol).foregroundStyle(n.client.tint) }
                    Text(n.name).lineLimit(1)
                }
            }.width(min: 280)
            TableColumn("Role") { Text($0.role).foregroundStyle(.secondary) }.width(110)
            TableColumn("CPU") { Text(Format.cpu($0.cpu)).monospacedDigit() }.width(70)
            TableColumn("Memory") { Text(Format.bytes($0.memory)).monospacedDigit() }.width(90)
            TableColumn("Power") { Text(Format.watts($0.watts)).monospacedDigit() }.width(80)
            TableColumn("Threads") { Text("\($0.threads)").monospacedDigit() }.width(70)
            TableColumn("Process id") { Text($0.pid).monospacedDigit().foregroundStyle(.secondary) }.width(80)
            TableColumn("") { n in
                if n.children != nil, let pid = Int32(n.pid) {
                    StopButton(root: pid, name: n.name).labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }.width(30)
        }
        .orNothingYet(model.processes.isEmpty, "No agent is running right now.")
        .scrollContentBackground(.hidden)
        .padding(12)
    }
}

/// Stands in for a page that has nothing to show, instead of empty tables and zeros.
struct NothingYet: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav
    var text: String?
    var body: some View {
        let names = AgentClient.allCases.filter(model.detected.contains).map(\.name).formatted()
        ContentUnavailableView {
            Label(
                text != nil ? "Nothing to show" : model.detected.isEmpty ? "No agents found" : "Nothing to show yet",
                systemImage: "binoculars")
        } description: {
            Text(
                text
                    ?? (model.detected.isEmpty
                        ? "Use a coding agent such as Claude Code, Codex, Grok or Gemini CLI on this Mac, and it appears here."
                        : "Found on this Mac: \(names). What they do appears here once one of them has a session."))
        } actions: {
            if text == nil, !model.detected.isDisjoint(with: AgentLaunch.clients) { Button("Start an Agent") { nav.launchShown = true } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
extension View {
    @ViewBuilder func orNothingYet(_ nothing: Bool, _ text: String? = nil) -> some View {
        opacity(nothing ? 0 : 1).overlay { if nothing { NothingYet(text: text) } }
    }
}
