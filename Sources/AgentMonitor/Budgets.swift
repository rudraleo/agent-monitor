import AgentMonitorCore
import AppKit
import SwiftUI

/// Budgets with what is spent and where the pace leads.
struct BudgetsPanel: View {
    @Environment(AppModel.self) private var model
    @State private var editing: Budget?
    var body: some View {
        Panel("Budgets", symbol: "chart.pie") {
            Button("Add a Budget…", systemImage: "plus") { editing = Budget() }.controlSize(.small)
        } content: {
            if model.alertSettings.budgets.isEmpty {
                Text(
                    "Set an amount for a day, week or month, for everything or one project or agent. You are told when it is used up, and before that when the pace leads past it."
                )
                .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(model.budgets) { b in
                Button {
                    editing = b.budget
                } label: {
                    BudgetLine(state: b).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Change this budget")
            }
        }
        .sheet(item: $editing) {
            BudgetSheet(budget: $0, isNew: !model.alertSettings.budgets.contains(where: { b in b.id == editing?.id }))
        }
    }
}

struct BudgetLine: View {
    let state: BudgetState
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(state.budget.name), \(state.budget.period.label.lowercased())").lineLimit(1)
                Spacer()
                Text("\(Format.cost(state.spent)) of \(Format.cost(state.budget.amount))").monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.callout)
            UsedBar(fraction: state.fraction, tint: state.isOver ? Palette.critical : state.willGoOver ? Palette.warning : Palette.good)
            Text(
                state.isOver
                    ? "Used up. Resets \(state.period.end.formatted(.dateTime.month(.abbreviated).day()))"
                    : "\(state.willGoOver ? "May run out: about" : "On course for about") \(Format.cost(state.projected)) at the pace of the last 7 days"
            )
            .font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct UsedBar: View {
    let fraction: Double, tint: Color
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(tint).frame(width: max(3, g.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: 5).accessibilityHidden(true)
    }
}

struct BudgetSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var budget: Budget
    let isNew: Bool
    @State private var projects: [String] = []
    var body: some View {
        VStack(spacing: 0) {
            Form {
                Picker("Period", selection: $budget.period) { ForEach(Budget.Period.allCases, id: \.self) { Text($0.label).tag($0) } }
                    .pickerStyle(.segmented)
                TextField("Amount in US dollars", value: $budget.amount, format: .number)
                Picker("Project", selection: $budget.project) {
                    Text("Every project").tag("")
                    ForEach(
                        projects.contains(budget.project) || budget.project.isEmpty ? projects : [budget.project] + projects, id: \.self
                    ) {
                        Text(($0 as NSString).abbreviatingWithTildeInPath).tag($0)
                    }
                }
                Picker("Agent", selection: $budget.client) {
                    Text("Every agent").tag(AgentClient?.none)
                    ForEach(AgentClient.allCases.filter { model.detected.contains($0) || budget.client == $0 }) {
                        Text($0.name).tag(Optional($0))
                    }
                }
                Toggle(isOn: $budget.countsPlan) {
                    Text("Include plan usage")
                    Text(
                        "Counts usage that a plan covers, at API list prices. Off, a budget leaves out what a plan covers and counts the rest, including agents that do not say who pays."
                    )
                }
            }
            .formStyle(.grouped)
            HStack {
                if !isNew {
                    Button("Remove", role: .destructive) {
                        model.alertSettings.budgets.removeAll { $0.id == budget.id }
                        done()
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    if let i = model.alertSettings.budgets.firstIndex(where: { $0.id == budget.id }) {
                        model.alertSettings.budgets[i] = budget
                    } else {
                        model.alertSettings.budgets.append(budget)
                    }
                    done()
                }
                .keyboardShortcut(.defaultAction).disabled(!(budget.amount > 0 && budget.amount < 1e9))
            }
            .padding(16)
        }
        .frame(width: 460)
        .task { projects = await model.query { try $0.projects() } ?? [] }
    }
    private func done() {
        dismiss()
        Task { await model.countBudgets() }
    }
}

/// What the agents' providers say is left of the plan.
struct LimitsPanel: View {
    @Environment(AppModel.self) private var model
    @State private var problem: String?
    private var offersReading: Bool { model.account?.isSubscription == true && !model.readsLimits && model.detected.contains(.claudeCode) }
    var body: some View {
        if !model.limits.isEmpty || (offersReading) {
            Panel("Plan limits", symbol: "gauge.with.dots.needle.50percent") {
                ForEach(model.limits) { LimitLine(limit: $0) }
                if offersReading {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("See how much of your Claude plan is used")
                            Text(
                                problem
                                    ?? "Claude Code gives this to its status line only. This adds to your status line in its settings, after a backup, and keeps what it shows."
                            )
                            .font(.caption).foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Palette.critical))
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button("Turn On") { Task { problem = await model.setReadsLimits(true) } }.controlSize(.small)
                    }
                }
            }
        }
    }
}

struct LimitLine: View {
    let limit: PlanLimit
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: limit.client.symbol).foregroundStyle(limit.client.tint)
                Text("\(limit.client.name), \(limit.window)").lineLimit(1)
                Spacer()
                Text("\(limit.used.formatted(.number.precision(.fractionLength(0))))% used").monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.callout)
            UsedBar(
                fraction: limit.used / 100,
                tint: limit.used >= 90 ? Palette.critical : limit.runsOut != nil ? Palette.warning : Palette.good)
            HStack(spacing: 4) {
                if let end = limit.runsOut { Text("At this pace it runs out \(when(end)).") }
                Text("Resets \(when(limit.resets)). Reported \(limit.at.formatted(.relative(presentation: .named))).")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
    private func when(_ d: Date) -> String {
        Calendar.current.isDateInToday(d)
            ? "at \(d.formatted(date: .omitted, time: .shortened))" : d.formatted(.dateTime.weekday().hour().minute())
    }
}

/// Saves a report as a file.
struct ExportButton: View {
    @Environment(AppModel.self) private var model
    let report: String
    let options: () -> [String: Any]
    @State private var problem: String?
    var body: some View {
        Menu("Export", systemImage: "square.and.arrow.up") {
            Button("CSV…") { save("csv") }
            Button("JSON…") { save("json") }
        }
        .menuStyle(.borderlessButton).labelStyle(.iconOnly).fixedSize().help("Save this as a file")
        .alert("The file could not be saved", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
        } message: {
            Text(problem ?? "")
        }
    }
    private func save(_ kind: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "agent-\(report)-\(Date.now.formatted(.iso8601.year().month().day())).\(kind)"
        guard panel.runModal() == .OK, let url = panel.url, let store = model.store else { return }
        let o = options()
        Task {
            do {
                try await offMainThrowing {
                    let t = try Reports(store: store, includesText: true, most: 100_000).run(report, o)
                    try (kind == "csv" ? t.csv : t.json).write(to: url, options: .atomic)
                }
            } catch { problem = error.localizedDescription }
        }
    }
}

/// Ends an agent and everything it started, after asking.
struct StopButton: View {
    @Environment(AppModel.self) private var model
    let root: Int32, name: String
    @State private var asks = false
    /// What was running when the question was asked. A process id can go to another program meanwhile.
    @State private var group: [AgentProcess] = []
    var body: some View {
        Button("Stop", systemImage: "stop.circle") {
            group = ProcessStop.group(root, in: model.processes)
            asks = true
        }
        .help("Stop this agent and everything it started").disabled(root <= 0)
        .confirmationDialog("Stop \(name)?", isPresented: $asks) {
            Button("Stop", role: .destructive) { stop() }
        } message: {
            Text("It and the \(max(0, group.count - 1)) processes it started are asked to quit. Work it has not saved may be lost.")
        }
    }
    private func stop() {
        // An app gets the chance to ask about unsaved work.
        if let p = group.first(where: { $0.pid == root }), ProcessStop.isRunning(p),
            let app = NSRunningApplication(processIdentifier: root), app.activationPolicy == .regular
        {
            app.terminate()
            return
        }
        ProcessStop.stop(group)
        model.checkStopped(name, group)
    }
}

/// Asks about processes that did not quit. It is part of the window, as the agent's own row is gone by then.
struct ForceStop: ViewModifier {
    @Environment(AppModel.self) private var model
    func body(content: Content) -> some View {
        content.confirmationDialog(
            "\(model.unstopped?.name ?? "") is still running",
            isPresented: Binding(get: { model.unstopped != nil }, set: { if !$0 { model.unstopped = nil } }), presenting: model.unstopped
        ) { u in
            Button("Force Stop", role: .destructive) { ProcessStop.stop(u.processes, force: true) }
        } message: { u in
            Text("\(u.processes.count) of its processes did not quit. Forcing them can lose work.")
        }
    }
}
