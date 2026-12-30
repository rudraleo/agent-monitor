import AgentMonitorCore
import SwiftUI

// Card, label and spacing values follow Mac Performance Monitor's MetricCard and
// dashboard panels (MIT, see THIRD_PARTY.md).

enum Format {
    static func bytes(_ v: UInt64) -> String { Int64(clamping: v).formatted(.byteCount(style: .memory)) }
    static func calls(_ n: Int) -> String { n == 1 ? "1 call" : "\(n.formatted()) calls" }
    static func tokens(_ v: Int) -> String { v.formatted(.number.notation(.compactName).precision(.significantDigits(1...3))) }
    static func cost(_ v: Double?) -> String {
        guard let v else { return "No price" }
        return v.formatted(.currency(code: "USD").precision(.fractionLength(v >= 1000 ? 0 : 2)))
    }
    static func cost(_ s: SessionRow) -> String {
        s.cost == nil && s.copiedCalls > 0 ? "In original" : cost(s.cost)
    }
    static func cpu(_ v: Double) -> String { "\(v.formatted(.number.precision(.fractionLength(v < 10 ? 1 : 0))))%" }
    static func watts(_ v: Double) -> String { "\(v.formatted(.number.precision(.fractionLength(2)))) W" }
    static func ms(_ v: Double) -> String {
        if v < 1000 { return "\(Int(v)) ms" }
        if v < 60_000 { return "\((v / 1000).formatted(.number.precision(.fractionLength(1)))) s" }
        return Duration.milliseconds(Int(min(v, 1e12))).formatted(
            .units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
    }
    static func model(_ m: String) -> String { m.isEmpty ? "Unknown model" : m.replacingOccurrences(of: "claude-", with: "") }
}

/// Light, dark, or whatever the Mac uses. Set on the whole app, so every window and the menu bar panel follow it.
enum Appearance: String, CaseIterable, Identifiable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"
    var id: String { rawValue }
    static let key = "appearance"

    @MainActor func apply() {
        NSApp.appearance =
            switch self {
            case .system: nil
            case .light: NSAppearance(named: .aqua)
            case .dark: NSAppearance(named: .darkAqua)
            }
    }
    @MainActor static func applySaved() {
        // Pictures don't depend on how this Mac looks.
        let e = ProcessInfo.processInfo.environment
        if e["AGENTMON_SNAPSHOT"] != nil { return (e["AGENTMON_DARK"] != nil ? Self.dark : .light).apply() }
        (UserDefaults.standard.string(forKey: key).flatMap(Self.init) ?? .system).apply()
    }
}

extension AgentClient {
    var tint: Color {
        switch self {
        case .claudeCode: Palette.orange
        case .claudeDesktop: Palette.magenta
        case .grokCLI: Palette.blue
        case .grokDesktop: Palette.violet
        case .grokBot: Palette.green
        case .antigravity: Palette.aqua
        case .codex, .aider: Palette.yellow
        case .geminiCLI: Palette.blue
        case .openCode: Palette.aqua
        case .copilotCLI: Palette.violet
        case .cline: Palette.green
        }
    }
    var symbol: String {
        switch self {
        case .claudeCode, .grokCLI, .codex, .geminiCLI, .openCode, .copilotCLI, .aider: "terminal"
        case .cline: "curlybraces"
        case .claudeDesktop, .grokBot: "macwindow"
        case .grokDesktop: "curlybraces"
        case .antigravity: "atom"
        }
    }
}

extension SessionStatus {
    var tint: Color {
        switch self {
        case .needsYou: Palette.critical
        case .working: Palette.good
        case .idle: Palette.warning
        case .standby: .secondary
        case .ended: .secondary
        }
    }
}

extension EventKind {
    var symbol: String {
        switch self {
        case .prompt: "person.fill"
        case .reply: "text.bubble"
        case .thinking: "brain"
        case .tool: "wrench.and.screwdriver"
        case .hook: "link"
        case .plan: "checklist"
        case .compaction: "arrow.down.right.and.arrow.up.left"
        case .error: "exclamationmark.triangle"
        case .system: "gearshape"
        }
    }
    var tint: Color {
        switch self {
        case .prompt: Palette.blue
        case .reply: .primary
        case .thinking: Palette.violet
        case .tool: Palette.aqua
        case .hook: .secondary
        case .plan: Palette.magenta
        case .compaction: Palette.yellow
        case .error: Palette.critical
        case .system: .secondary
        }
    }
}

extension View {
    func card(padding: CGFloat = 13, radius: CGFloat = 10) -> some View {
        self.padding(padding)
            .background(RoundedRectangle(cornerRadius: radius).fill(.quaternary.opacity(0.32)))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
    }
}

struct CardLabel: View {
    let text: String
    var tint: Color?
    var body: some View {
        HStack(spacing: 5) {
            if let tint { Circle().fill(tint).frame(width: 6, height: 6) }
            Text(text).textCase(.uppercase).font(.caption2.weight(.semibold)).tracking(0.6)
                .foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

struct MetricCard: View {
    let label: String
    let value: String
    var detail = ""
    var tint: Color = .accentColor
    var chart: TrendChart?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CardLabel(text: label, tint: tint)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(value).font(.title3.monospacedDigit().weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            if let chart, chart.times.count > 1 { chart.equatable() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .card()
        .accessibilityElement(children: .combine)
    }
}

extension EnvironmentValues {
    /// Panels in a row stretch to the same height when this is set.
    @Entry var panelFills = false
}

struct Panel<Content: View, Trailing: View>: View {
    @Environment(\.panelFills) private var fills
    let title: String
    let symbol: String
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    init(_ title: String, symbol: String, @ViewBuilder trailing: () -> Trailing = { EmptyView() }, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.trailing = trailing()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: symbol).foregroundStyle(.secondary)
                Text(title).font(.headline)
                Spacer()
                trailing
            }
            content
        }
        .frame(maxWidth: .infinity, maxHeight: fills ? .infinity : nil, alignment: .topLeading)
        .card(padding: 16, radius: 12)
    }
}

struct Pill: View {
    let text: String
    let tint: Color
    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(tint).frame(width: 6, height: 6)
            Text(text).font(.caption2.weight(.medium))
        }
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.16)))
        .fixedSize()
    }
}

struct StatusPill: View {
    let session: SessionRow
    var body: some View {
        Pill(text: session.status == .standby && session.movedTo != nil ? "Moved" : session.status.label, tint: session.status.tint)
            .help(
                session.movedTo != nil
                    ? "This conversation was moved to the background and goes on there."
                    : session.statusIsEstimated
                        ? "Estimated from recent file activity; this agent publishes no live status." : "Reported by the agent.")
    }
}

struct ContextBar: View {
    let session: SessionRow
    var body: some View {
        if session.contextLimit > 0 {
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(fullnessTint(session.contextFraction).opacity(0.2))
                    Capsule().fill(fullnessTint(session.contextFraction))
                        .frame(width: max(3, g.size.width * session.contextFraction))
                }
            }
            .frame(height: 4)
            .accessibilityLabel("Context \(Int(session.contextFraction * 100)) percent full")
        }
    }
}

enum Range: String, CaseIterable, Identifiable {
    case hour = "1 hour"
    case day = "24 hours"
    case week = "7 days"
    case month = "30 days"
    case all = "All"
    var id: String { rawValue }
    var since: Date {
        switch self {
        case .hour: .now.addingTimeInterval(-3600)
        case .day: .now.addingTimeInterval(-86400)
        case .week: Calendar.current.startOfDay(for: .now.addingTimeInterval(-6 * 86400))
        case .month: Calendar.current.startOfDay(for: .now.addingTimeInterval(-29 * 86400))
        case .all: .distantPast
        }
    }
    var bucket: TimeInterval { self == .hour ? 300 : self == .day ? 3600 : 86400 }
    /// The range in a sentence, with the size of one bar.
    var phrase: String {
        switch self {
        case .hour: "last hour, every 5 minutes"
        case .day: "last 24 hours, by hour"
        case .week: "last 7 days, by day"
        case .month: "last 30 days, by day"
        case .all: "all history, by day"
        }
    }
}

struct RangePicker: View {
    @Binding var range: Range
    var body: some View {
        Picker("Range", selection: $range) { ForEach(Range.allCases) { Text($0.rawValue).tag($0) } }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
    }
}

/// Reloads when the inputs change or when new history has been stored.
struct ReloadKey<T: Equatable>: Equatable {
    let input: T
    let revision: Int
}
