import AgentMonitorCore
import Charts
import SwiftUI

/// What a chart says about the place under the pointer.
struct ChartReading {
    struct Row { var name: String, value: String, tint: Color? }
    /// The stretch of time to mark. Equal dates mark a line.
    var from: Date, to: Date
    var title: String
    var rows: [Row]
}

/// Marks the time under the pointer and shows its figures. Keeps the pointer to itself, so the chart is not drawn again.
struct ChartPointer: View {
    let proxy: ChartProxy
    let reading: (Date) -> ChartReading?
    @State private var pointer: CGFloat?
    @State private var tip = CGSize.zero

    var body: some View {
        GeometryReader { g in
            if let frame = proxy.plotFrame.map({ g[$0] }) {
                ZStack(alignment: .topLeading) {
                    Color.clear
                    if let pointer, let date = proxy.value(atX: pointer, as: Date.self), let r = reading(date),
                        let a = proxy.position(forX: r.from), let b = proxy.position(forX: r.to)
                    {
                        Color.primary.opacity(b - a > 1 ? 0.08 : 0.4).frame(width: max(1, b - a), height: frame.height).offset(x: a)
                        table(r)
                            .onGeometryChange(for: CGSize.self) {
                                $0.size
                            } action: {
                                tip = $0
                            }
                            .offset(x: b + 8 + tip.width <= frame.width ? b + 8 : max(0, a - 8 - tip.width), y: 4)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let p) = phase { pointer = min(max(0, p.x), frame.width - 0.5) } else { pointer = nil }
                }
                .frame(width: frame.width, height: frame.height).offset(x: frame.minX, y: frame.minY)
            }
        }
    }

    private func table(_ r: ChartReading) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(r.title).fontWeight(.semibold)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                ForEach(Array(r.rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        HStack(spacing: 5) {
                            RoundedRectangle(cornerRadius: 2).fill(row.tint ?? .clear).frame(width: 8, height: 8)
                            Text(row.name).foregroundStyle(.secondary)
                        }
                        Text(row.value).monospacedDigit().gridColumnAlignment(.trailing)
                    }
                }
            }
        }
        .font(.caption).fixedSize().modifier(TipStyle())
    }
}

struct UsageChartPanel: View {
    let title: String
    let points: [UsagePoint]
    /// Where the range starts; the distant past starts at the first usage.
    let from: Date
    let bucket: TimeInterval
    let metric: Store.UsageMetric
    var details: (() -> Void)?

    @Environment(AppModel.self) private var model
    @Environment(\.panelFills) private var fills
    @State private var width: CGFloat = 600

    private struct Block: Identifiable {
        var id: String { "\(column)-\(slot)" }
        var column: Int, slot: Int, name: String, from: Double, to: Double
    }

    private func label(_ v: Double) -> String { metric == .cost ? Format.cost(v) : Format.tokens(Int(v)) }
    private func slot(_ m: String) -> Int { model.colorSlots.firstIndex(of: m) ?? Palette.series.count }
    private func name(_ slot: Int, _ ps: [UsagePoint]) -> String {
        let names = Set(ps.map(\.series))
        return slot < Palette.series.count || names.count == 1 ? Format.model(names.first ?? "") : "\(names.count) others"
    }

    private var columns: [DateInterval] {
        guard let first = points.map(\.ts).min(), let last = points.map(\.ts).max() else { return [] }
        return Axis.buckets(from: from == .distantPast ? first.addingTimeInterval(bucket / 2) : from, to: max(.now, last), size: bucket)
    }

    /// Stacked in palette order, which is what keeps touching colours distinct.
    private func blocks(_ columns: [DateInterval]) -> [Block] {
        // The middle of a bucket finds its column even when the clocks have changed since.
        Dictionary(grouping: points) { Axis.index(of: $0.ts.addingTimeInterval(bucket / 2), in: columns) ?? -1 }
            .filter { $0.key >= 0 }
            .flatMap { column, ps in
                var base = 0.0
                return Dictionary(grouping: ps) { slot($0.series) }.sorted { $0.key < $1.key }.map { s, ps in
                    let from = base
                    base += ps.reduce(0) { $0 + $1.value }
                    return Block(column: column, slot: s, name: name(s, ps), from: from, to: base)
                }
            }
    }

    private var legend: [(slot: Int, name: String, value: Double)] {
        Dictionary(grouping: points) { slot($0.series) }.sorted { $0.key < $1.key }.map { s, ps in
            (s, name(s, ps), ps.reduce(0) { $0 + $1.value })
        }
    }

    private func middle(_ i: DateInterval) -> Date { i.start.addingTimeInterval(i.duration / 2) }

    private func tick(_ d: DateInterval) -> String {
        if bucket < 3600 { return d.start.formatted(date: .omitted, time: .shortened) }
        if bucket < 86400 { return d.start.formatted(.dateTime.hour()) }
        return d.start.formatted(
            from != .distantPast && from > .now.addingTimeInterval(-8 * 86400) ? .dateTime.weekday().day() : .dateTime.day().month())
    }

    private func reading(_ d: DateInterval, _ blocks: [Block]) -> ChartReading {
        let title =
            bucket >= 86400
            ? d.start.formatted(.dateTime.weekday(.wide).day().month())
            : "\(d.start.formatted(.dateTime.weekday().hour().minute())) – \(d.end.formatted(date: .omitted, time: .shortened))"
        var rows = blocks.sorted { $0.slot > $1.slot }.map {
            ChartReading.Row(name: $0.name, value: label($0.to - $0.from), tint: Palette.color(slot: $0.slot))
        }
        if rows.count != 1 {
            rows.append(.init(name: rows.isEmpty ? "No usage" : "Total", value: label(blocks.map(\.to).max() ?? 0), tint: nil))
        }
        return ChartReading(from: d.start, to: d.end, title: title, rows: rows)
    }

    private var axisTitle: String {
        "\(metric == .cost ? "US dollars" : metric == .output ? "Output tokens" : "Tokens") \(bucket >= 86400 ? "per day" : bucket >= 3600 ? "per hour" : "every 5 minutes")"
    }

    var body: some View {
        Panel(title, symbol: "chart.bar") {
            Text(label(points.reduce(0) { $0 + $1.value })).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            if let details { DetailsLink(action: details) }
        } content: {
            let columns = columns
            if columns.isEmpty {
                ContentUnavailableView("No usage in this range", systemImage: "chart.bar").frame(
                    maxWidth: .infinity, minHeight: 200, maxHeight: fills ? .infinity : 200)
            } else {
                let blocks = blocks(columns)
                let top = Axis.top(blocks.map(\.to).max() ?? 1)
                let bar = MarkDimension.fixed(min(28, max(1, (width - 50) / CGFloat(columns.count) * 0.64)))
                // Counted back from the newest, which is always labelled.
                let every = max(1, Int((Double(columns.count) / max(2, width / 72)).rounded(.up)))
                let ticks = columns.indices.filter { (columns.count - 1 - $0) % every == 0 }
                VStack(alignment: .leading, spacing: 6) {
                    Text(axisTitle).font(.caption).foregroundStyle(.secondary)
                    Chart {
                        ForEach(blocks) { b in
                            BarMark(
                                x: .value("Time", middle(columns[b.column])), yStart: .value("From", b.from),
                                yEnd: .value(metric.rawValue, b.to), width: bar
                            )
                            .foregroundStyle(Palette.color(slot: b.slot))
                        }
                        // A thin gap between touching blocks, unless a block is too small to spare it.
                        ForEach(blocks.filter { $0.from > 0 && $0.to - $0.from > top * 0.02 }) { b in
                            RectangleMark(
                                x: .value("Time", middle(columns[b.column])), y: .value("Gap", b.from), width: bar, height: .fixed(2)
                            )
                            .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                        }
                    }
                    .chartXScale(domain: columns[0].start...columns[columns.count - 1].end)
                    .chartYScale(domain: 0...top)
                    .chartXAxis {
                        AxisMarks(values: ticks.map { middle(columns[$0]) }) { v in
                            AxisTick(length: 3).foregroundStyle(Palette.gridline)
                            AxisValueLabel(anchor: .top, collisionResolution: .disabled) {
                                if let d = v.as(Date.self), let i = Axis.index(of: d, in: columns) { Text(tick(columns[i])).fixedSize() }
                            }
                        }
                    }
                    .chartYAxis {
                        AxisMarks { v in
                            AxisGridLine().foregroundStyle(Palette.gridline)
                            AxisValueLabel {
                                if let d = v.as(Double.self) {
                                    Text(
                                        metric == .cost
                                            ? d.formatted(.currency(code: "USD").precision(.fractionLength(top < 10 ? 2 : 0))) : label(d))
                                }
                            }
                        }
                    }
                    .chartOverlay { proxy in
                        ChartPointer(proxy: proxy) { date in
                            Axis.index(of: date, in: columns).map { i in reading(columns[i], blocks.filter { $0.column == i }) }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.width
                    } action: {
                        width = $0
                    }
                }
                .frame(minHeight: fills ? 150 : 220, maxHeight: fills ? .infinity : 220)
                .zIndex(1)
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
