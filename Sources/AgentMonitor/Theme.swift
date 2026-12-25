import AgentMonitorCore
import Charts
import SwiftUI

// Card, label and spacing values follow Mac Performance Monitor's MetricCard and
// dashboard panels (MIT, see THIRD_PARTY.md).

enum Format {
    static func bytes(_ v: UInt64) -> String { Int64(clamping: v).formatted(.byteCount(style: .memory)) }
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
        return Duration.milliseconds(Int(min(v, 1e12))).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
    }
    static func model(_ m: String) -> String { m.isEmpty ? "Unknown model" : m.replacingOccurrences(of: "claude-", with: "") }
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
        case .codex: Palette.yellow
        }
    }
    var symbol: String {
        switch self {
        case .claudeCode, .grokCLI, .codex: "terminal"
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

/// A small line without axes. Drawn directly, as a full chart costs far more and these change all the time.
struct Sparkline: View, Equatable {
    let times: [Double]
    let values: [Double]
    let top: Double
    let tint: Color
    var isFilled = false
    /// How many seconds the width stands for, ending at the newest value; nil fits the line.
    var span: Double?

    var body: some View {
        ZStack {
            if isFilled { Line(sparkline: self, isArea: true).fill(tint.opacity(0.10)) }
            Line(sparkline: self, isArea: false).stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
    }

    private struct Line: Shape {
        let sparkline: Sparkline
        let isArea: Bool
        func path(in r: CGRect) -> Path {
            let s = sparkline
            guard let first = s.times.first, let last = s.times.last, s.times.count > 1, last > first else { return Path() }
            let width = s.span ?? last - first, start = last - width, h = r.height - 2
            func x(_ t: Double) -> Double { max(0, (t - start) / width) * r.width }
            return Path { p in
                p.addLines(zip(s.times, s.values).map { CGPoint(x: x($0), y: 1 + h * (1 - min(max($1 / s.top, 0), 1))) })
                guard isArea else { return }
                p.addLine(to: CGPoint(x: x(last), y: r.height))
                p.addLine(to: CGPoint(x: x(first), y: r.height))
                p.closeSubpath()
            }
        }
    }
}

struct MetricCard: View {
    let label: String
    let value: String
    var detail = ""
    var tint: Color = .accentColor
    var samples: [(Date, Double)] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CardLabel(text: label, tint: tint)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(value).font(.title3.monospacedDigit().weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            if samples.count > 1 {
                Sparkline(times: samples.map(\.0.timeIntervalSince1970), values: samples.map(\.1), top: max(samples.map(\.1).max() ?? 1, 0.001) * 1.1, tint: tint, isFilled: true)
                .equatable()
                .frame(height: 44)
                .accessibilityHidden(true)
            }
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
        Pill(text: session.status.label, tint: session.status.tint)
            .help(session.statusIsEstimated ? "Estimated from recent file activity; this agent publishes no live status." : "Reported by the agent.")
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
    case day = "24 hours", week = "7 days", month = "30 days", all = "All"
    var id: String { rawValue }
    var since: Date {
        switch self {
        case .day: .now.addingTimeInterval(-86400)
        case .week: Calendar.current.startOfDay(for: .now.addingTimeInterval(-6 * 86400))
        case .month: Calendar.current.startOfDay(for: .now.addingTimeInterval(-29 * 86400))
        case .all: .distantPast
        }
    }
    var bucket: TimeInterval { self == .day ? 3600 : 86400 }
}

struct RangePicker: View {
    @Binding var range: Range
    var body: some View {
        Picker("Range", selection: $range) { ForEach(Range.allCases) { Text($0.rawValue).tag($0) } }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
    }
}

/// Reloads when the inputs change or when new history has been stored.
struct ReloadKey<T: Equatable>: Equatable { let input: T; let revision: Int }
