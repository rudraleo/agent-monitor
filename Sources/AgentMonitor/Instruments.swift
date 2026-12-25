import AgentMonitorCore
import Charts
import SwiftUI

// Layouts modelled on Mac Performance Monitor's Hardware page (MIT, see THIRD_PARTY.md).

struct DetailsLink: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right").font(.caption2)
                Text("Details").font(.caption)
            }
        }
        .buttonStyle(.plain).foregroundStyle(.tint)
    }
}

/// Labels in one column, values in the next.
struct FactRows: View {
    let facts: [(String, String)]
    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 6) {
            ForEach(facts, id: \.0) { f in
                GridRow {
                    Text(f.0).foregroundStyle(.secondary).fixedSize()
                    Text(f.1).textSelection(.enabled).lineLimit(1).truncationMode(.middle).help(f.1)
                }
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

func fullnessTint(_ f: Double) -> Color { f >= 0.9 ? Palette.critical : f >= 0.7 ? Palette.warning : Palette.context }

struct Ring: View {
    let fraction: Double
    var body: some View {
        ZStack {
            Circle().stroke(fullnessTint(fraction).opacity(0.2), lineWidth: 8)
            Circle().trim(from: 0, to: fraction)
                .stroke(fullnessTint(fraction), style: StrokeStyle(lineWidth: 8, lineCap: .butt)).rotationEffect(.degrees(-90))
            Text(fraction, format: .percent.precision(.fractionLength(0))).font(.callout.monospacedDigit().weight(.semibold))
        }
        .frame(width: 74, height: 74).padding(4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Int(fraction * 100)) percent full")
    }
}

/// A hundred squares, each one percent of the limit, coloured by what fills it.
struct ContextGrid: View {
    let slices: [(name: String, tokens: Int, color: Color)]
    let limit: Int

    private var cells: [(name: String, color: Color)?] {
        var out: [(name: String, color: Color)?] = []
        var sum = 0.0
        // Cumulative rounding keeps the filled count right however small the slices are.
        for s in slices {
            sum += Double(s.tokens)
            let end = min(100, Int((sum / Double(max(1, limit)) * 100).rounded()))
            while out.count < end { out.append((s.name, s.color)) }
        }
        return out + Array(repeating: nil, count: 100 - out.count)
    }

    var body: some View {
        let cells = cells
        Grid(horizontalSpacing: 4, verticalSpacing: 4) {
            ForEach(0..<4, id: \.self) { row in
                GridRow {
                    ForEach(0..<25, id: \.self) { col in
                        let c = cells[row * 25 + col]
                        RoundedRectangle(cornerRadius: 3).fill(c?.color ?? Color.primary.opacity(0.08))
                            .frame(maxWidth: 26).frame(height: 18).help(c?.name ?? "Free")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }
}

/// One agent application: whether it is in use, and what it costs this Mac.
struct AgentTile: View {
    let client: AgentClient
    let processes: [AgentProcess]
    let open: [SessionRow]
    let samples: [ResourceSample]
    let top: Double

    private var status: (text: String, tint: Color?) {
        let asking = open.filter { $0.status == .needsYou }.count, working = open.filter { $0.status == .working }.count
        if processes.isEmpty { return ("Not running", nil) }
        if asking > 0 { return ("\(asking) waiting for you", Palette.critical) }
        if working > 0 { return ("\(working) working, \(open.count) open", Palette.good) }
        return (open.isEmpty ? "Running" : "\(open.count) open", nil)
    }

    var body: some View {
        let running = !processes.isEmpty
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: client.symbol).foregroundStyle(running ? client.tint : .secondary).frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(client.name).font(.callout.weight(.semibold)).foregroundStyle(running ? .primary : .secondary)
                    HStack(spacing: 5) {
                        if let tint = status.tint { Circle().fill(tint).frame(width: 6, height: 6) }
                        Text(status.text).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Chart(samples) { s in
                LineMark(x: .value("Time", s.ts), y: .value("CPU", min(s.cpu, top))).foregroundStyle(Palette.cpu)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
            .chartXScale(domain: Date.now.addingTimeInterval(-300)...Date.now)
            .chartYScale(domain: 0...top)
            .chartXAxis(.hidden).chartYAxis(.hidden)
            .frame(height: 34)
            .overlay(alignment: .bottom) { Palette.gridline.frame(height: 1) }
            HStack(alignment: .top, spacing: 6) {
                fact("CPU", running ? Format.cpu(processes.reduce(0) { $0 + $1.cpu }) : "–")
                fact("Memory", running ? Format.bytes(processes.reduce(0) { $0 + $1.memory }) : "–")
                fact("Power", running ? Format.watts(processes.reduce(0) { $0 + $1.watts }) : "–")
            }
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .windowBackgroundColor).opacity(0.7)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5))
        .help(running ? "\(processes.count) processes, counting everything it started" : "")
        .accessibilityElement(children: .combine)
    }

    private func fact(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.caption.monospacedDigit().weight(.medium)).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// As many rows as the space allows. The space is measured on an empty view, so the rows
/// never hold the panel open when the window shrinks.
struct FittedRows<Item: Identifiable, Row: View>: View {
    let items: [Item]
    let rowHeight: CGFloat
    let minimum: Int
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        Color.clear
            .frame(maxWidth: .infinity, minHeight: CGFloat(minimum) * rowHeight, maxHeight: .infinity)
            .overlay(alignment: .top) {
                GeometryReader { g in
                    VStack(spacing: 0) {
                        ForEach(items.prefix(max(minimum, Int(g.size.height / rowHeight)))) { row($0).frame(height: rowHeight) }
                    }
                }
            }
    }
}

struct ActivityLine: View {
    let event: EventRow
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: event.kind.symbol).foregroundStyle(event.kind.tint).frame(width: 18)
            Text(event.kind == .tool ? ToolName.short(event.tool) : event.kind.label).fontWeight(.medium).frame(width: 120, alignment: .leading)
            Text(event.title).foregroundStyle(.secondary).truncationMode(.tail)
            Spacer(minLength: 12)
            if event.status == "error" { Pill(text: "Failed", tint: Palette.critical) }
            Text(event.sessionTitle).font(.caption).foregroundStyle(.secondary).frame(width: 190, alignment: .trailing)
            Text(event.ts, format: .dateTime.hour().minute().second()).font(.caption.monospacedDigit()).foregroundStyle(.tertiary).frame(width: 84, alignment: .trailing)
        }
        .font(.callout).lineLimit(1).contentShape(Rectangle())
    }
}
