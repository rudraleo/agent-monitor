import AgentMonitorCore
import SwiftUI
import UserNotifications

extension AlertKind {
    var label: String {
        switch self {
        case .needsYou: "Needs you"
        case .waiting: "Waiting for you"
        case .tokens: "Many tokens"
        case .stuck: "Stuck agent"
        case .failures: "Repeated failures"
        case .cpu: "High CPU"
        case .memory: "High memory"
        case .context: "Context nearly full"
        case .cost: "Daily cost"
        case .budget: "Budgets"
        case .planLimit: "Plan limits"
        case .loop: "Going in circles"
        case .clash: "Shared folder"
        case .risky: "Risky actions"
        case .weekly: "Weekly summary"
        }
    }
    var symbol: String {
        switch self {
        case .needsYou: "exclamationmark.bubble"
        case .waiting: "clock.badge.questionmark"
        case .tokens: "number"
        case .stuck: "hourglass"
        case .failures: "exclamationmark.triangle"
        case .cpu: "cpu"
        case .memory: "memorychip"
        case .context: "square.stack.3d.up"
        case .cost: "dollarsign.circle"
        case .budget: "chart.pie"
        case .planLimit: "gauge.with.dots.needle.50percent"
        case .loop: "arrow.trianglehead.2.clockwise"
        case .clash: "folder.badge.person.crop"
        case .risky: "exclamationmark.shield"
        case .weekly: "calendar"
        }
    }
    var tint: Color {
        switch self {
        case .needsYou, .failures: Palette.critical
        case .stuck, .waiting, .loop, .clash, .risky: Palette.warning
        case .tokens: Palette.tokens
        case .cpu: Palette.cpu
        case .memory: Palette.memory
        case .context: Palette.context
        case .cost, .budget, .weekly: Palette.cost
        case .planLimit: Palette.magenta
        }
    }
    var explanation: String {
        switch self {
        case .needsYou: "An agent is waiting for a permission or an answer. Turn this on for each agent in Settings > Connect."
        case .waiting: "It has been your turn in an open session for this long."
        case .tokens: "One session has used this many tokens, cached ones included."
        case .stuck: "A session that reports its status is marked as working, but nothing has happened for this long and nothing it started is using the CPU."
        case .failures: "This many tool calls or API requests fail in one session within 10 minutes."
        case .cpu: "An agent and everything it started stay above this for 5 minutes. 100% is one core."
        case .memory: "An agent and everything it started stay above this for a minute."
        case .context: "How far a session is toward the point where it compacts."
        case .cost: "API charges today, estimated at list prices. Usage covered by a plan is left out unless you include it."
        case .budget: "A budget is used up, or the pace of the last 7 days leads past it. Set budgets on the Usage page."
        case .planLimit: "This much of a plan's allowance is used, as the agent reports it."
        case .loop: "The same call fails this many times within 10 minutes, or one file is edited twice as often while calls fail."
        case .clash: "Two sessions are working in the same folder at the same time, so each can overwrite the other's changes."
        case .risky: "An agent deleted files, forced a push, opened a file with secrets or did something else that is hard to undo. It tells you afterwards and stops nothing. The Tools page lists them all."
        case .weekly: "What last week cost next to the week before, and the top projects. Shown once, when a new week has begun."
        }
    }
}

struct AlertsView: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav
    @State private var history: [FiredAlert] = []
    @State private var blocked = false

    var body: some View {
        @Bindable var model = model
        ScrollView {
            VStack(spacing: 16) {
                if blocked {
                    HStack {
                        Label { Text("macOS is not showing notifications from Agent Monitor.") } icon: { Image(systemName: "bell.slash.fill").foregroundStyle(Palette.warning) }
                        Spacer()
                        Button("Open Notification Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                        }
                    }
                    .card(padding: 14, radius: 12)
                }
                Panel("Alert me when", symbol: "bell") {
                    ForEach(AlertKind.allCases) { k in
                        HStack(spacing: 12) {
                            Image(systemName: k.symbol).foregroundStyle(k.tint).frame(width: 20)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(k.label)
                                Text(k.explanation).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            switch k {
                            case .needsYou, .budget, .clash, .risky, .weekly: EmptyView()
                            case .loop: limit(k, $model.alertSettings.loopCount, unit: "", step: 1, in: 2...100)
                            case .planLimit: limit(k, $model.alertSettings.planPercent, unit: "%", step: 5, in: 10...100)
                            case .waiting: limit(k, $model.alertSettings.waitingMinutes, unit: "min", step: 5, in: 1...1440)
                            case .tokens: limit(k, $model.alertSettings.tokenMillions, unit: "M", step: 10, in: 1...100_000)
                            case .stuck: limit(k, $model.alertSettings.stuckMinutes, unit: "min", step: 5, in: 2...240)
                            case .failures: limit(k, $model.alertSettings.failureCount, unit: "", step: 1, in: 2...100)
                            case .cpu: limit(k, $model.alertSettings.cpuPercent, unit: "%", step: 50, in: 50...3200)
                            case .memory: limit(k, $model.alertSettings.memoryGB, unit: "GB", step: 1, in: 1...512)
                            case .context: limit(k, $model.alertSettings.contextPercent, unit: "%", step: 5, in: 10...100)
                            case .cost:
                                Toggle("Include plan usage", isOn: Binding(
                                    get: { model.alertSettings.costIncludesPlan == true }, set: { model.alertSettings.costIncludesPlan = $0 }))
                                    .toggleStyle(.checkbox).font(.caption).disabled(!model.alertSettings.enabled.contains(.cost))
                                limit(k, $model.alertSettings.dailyCost, unit: "USD", step: 25, in: 1...100_000)
                            }
                            Toggle(k.label, isOn: Binding(
                                get: { model.alertSettings.enabled.contains(k) },
                                set: { if $0 { model.alertSettings.enabled.insert(k) } else { model.alertSettings.enabled.remove(k) } }))
                                .toggleStyle(.switch).labelsHidden().controlSize(.small)
                        }
                        if k != AlertKind.allCases.last { Divider() }
                    }
                }
                WebhooksPanel()
                Panel("Recent alerts", symbol: "clock") {
                    if model.unseenAlerts > 0 { Button("Mark All as Seen") { Task { await model.markSeen() } }.controlSize(.small) }
                } content: {
                    if history.isEmpty { Text("No alerts yet.").foregroundStyle(.secondary) }
                    ForEach(history) { a in
                        HStack(alignment: .top, spacing: 8) {
                            Button {
                                if !a.seen { Task { await model.markSeen(a) } }
                                if let s = a.session { nav.open(session: s) }
                            } label: { HStack(alignment: .top, spacing: 12) {
                                Circle().fill(a.seen ? .clear : Color.accentColor).frame(width: 7, height: 7).padding(.top, 5)
                                    .accessibilityLabel(a.seen ? "Seen" : "Not seen")
                                Image(systemName: a.kind.symbol).foregroundStyle(a.kind.tint).frame(width: 20)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(a.title).fontWeight(a.seen ? .regular : .semibold).lineLimit(1)
                                    Text(a.body).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Spacer()
                                Text(a.ts, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle()) }
                            .buttonStyle(.plain).help(a.session == nil ? "" : "Open this session")
                            Button("Mark as seen", systemImage: "checkmark") { Task { await model.markSeen(a) } }
                                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Mark as seen")
                                .opacity(a.seen ? 0 : 1).disabled(a.seen).accessibilityHidden(a.seen)
                        }
                    }
                }
            }
            .padding(20).frame(maxWidth: 820).frame(maxWidth: .infinity)
        }
        .task(id: model.alertsChanged) { history = await model.query { try $0.alerts() } ?? [] }
        .task {
            // Checked repeatedly so the notice goes away once it is fixed in System Settings.
            while !Task.isCancelled {
                let s = await UNUserNotificationCenter.current().notificationSettings()
                blocked = s.authorizationStatus != .authorized || s.alertStyle == .none
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func limit(_ k: AlertKind, _ value: Binding<Double>, unit: String, step: Double, in range: ClosedRange<Double>) -> some View {
        // Clamped here because typed values bypass the stepper's range.
        let safe = Binding(get: { value.wrappedValue }, set: { value.wrappedValue = min(max($0, range.lowerBound), range.upperBound) })
        return HStack(spacing: 4) {
            TextField(k.label, value: safe, format: .number).labelsHidden().multilineTextAlignment(.trailing).frame(width: 64)
            Text(unit).foregroundStyle(.secondary).frame(width: 32, alignment: .leading)
            Stepper(k.label, value: safe, in: range, step: step).labelsHidden()
        }
        .disabled(!model.alertSettings.enabled.contains(k))
    }
}
