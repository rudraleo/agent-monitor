import AgentMonitorCore
import SwiftUI

/// What a small chart measures, which decides how its axis and readings are written.
enum Measure {
    case cpu, memory, power, tokens

    func text(_ v: Double) -> String {
        switch self {
        case .cpu: Format.cpu(v)
        case .memory: Format.bytes(UInt64(max(0, v)))
        case .power: Format.watts(v)
        case .tokens: Format.tokens(Int(v))
        }
    }
    /// Shorter than `text`, for round numbers beside the plot.
    func tick(_ v: Double) -> String {
        switch self {
        case .cpu: "\(v.formatted(.number.precision(.significantDigits(1...3)).grouping(.never)))%"
        case .power: "\(v.formatted(.number.precision(.significantDigits(1...3)))) W"
        case .memory, .tokens: text(v)
        }
    }
}

/// A small chart with its scale beside it, its times below, and a reading under the pointer.
/// Drawn with shapes, as a full chart costs far more and these change all the time.
struct TrendChart: View, Equatable {
    let times: [Double]
    let values: [Double]
    let measure: Measure
    let tint: Color
    var height: CGFloat = 40
    var isFilled = true
    /// Seconds one bar stands for; nil draws a line.
    var bucket: Double?
    /// The top of the scale; nil fits the values.
    var top: Double?
    /// Seconds the width stands for, ending at the newest value; nil fits the values.
    var span: Double?

    init(
        times: [Double], values: [Double], measure: Measure, tint: Color, height: CGFloat = 40, isFilled: Bool = true,
        bucket: Double? = nil, top: Double? = nil, span: Double? = nil
    ) {
        (self.times, self.values, self.measure, self.tint, self.height) = (times, values, measure, tint, height)
        (self.isFilled, self.bucket, self.top, self.span) = (isFilled, bucket, top, span)
    }

    init(
        samples: [ResourceSample], _ value: KeyPath<ResourceSample, Double>, measure: Measure, tint: Color, height: CGFloat = 40,
        isFilled: Bool = true, top: Double? = nil, span: Double? = nil
    ) {
        self.init(
            times: samples.map(\.ts.timeIntervalSince1970), values: samples.map { $0[keyPath: value] }, measure: measure, tint: tint,
            height: height, isFilled: isFilled, top: top, span: span)
    }

    private static let scaleWidth: CGFloat = 40

    var body: some View {
        let plot = Plot(self)
        let end = plot.end - (bucket ?? 0)
        VStack(spacing: 2) {
            HStack(spacing: 5) {
                ZStack {
                    if bucket != nil {
                        Marks(plot: plot, kind: .bars).fill(tint)
                    } else {
                        if isFilled { Marks(plot: plot, kind: .area).fill(tint.opacity(0.10)) }
                        Marks(plot: plot, kind: .line).stroke(tint, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    }
                }
                .overlay(alignment: .top) { Palette.gridline.frame(height: 1) }
                .overlay(alignment: .bottom) { Palette.gridline.frame(height: 1) }
                .overlay { if times.count > 1 { TrendPointer(plot: plot, measure: measure, tint: tint) } }
                VStack(alignment: .leading) {
                    Text(measure.tick(plot.top))
                    Spacer(minLength: 0)
                    Text("0")
                }
                .frame(width: Self.scaleWidth, alignment: .leading)
            }
            .frame(height: height)
            .zIndex(1)
            HStack {
                if times.count > 1 {
                    Text(label(plot.start))
                    Spacer(minLength: 2)
                    if span == nil {
                        Text(label((plot.start + end) / 2))
                        Spacer(minLength: 2)
                    }
                    Text(bucket == nil ? "now" : label(end))
                } else {
                    Text(" ")
                }
            }
            .padding(.trailing, Self.scaleWidth + 5)
        }
        .font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary)
    }

    private var summary: String {
        guard let low = values.min(), let high = values.max(), let first = times.first, times.count > 1 else { return "" }
        return "Between \(measure.text(low)) and \(measure.text(high)) since \(label(first))"
    }

    private func label(_ t: Double) -> String {
        if let span { return "\(Int(span / 60)) min ago" }
        let date = Date(timeIntervalSince1970: t)
        let width = (times.last ?? 0) - (times.first ?? 0)
        if let bucket, bucket >= 86400 { return date.formatted(.dateTime.day().month()) }
        return width <= 86400 * 1.1
            ? date.formatted(date: .omitted, time: .shortened)
            : width < 86400 * 3 ? date.formatted(.dateTime.weekday().hour()) : date.formatted(.dateTime.day().month())
    }

    /// Where values sit in a unit square.
    struct Plot {
        let times: [Double], values: [Double]
        let start: Double, end: Double, top: Double
        let bucket: Double?
        /// Points further apart than this are not joined: nothing was recorded between them.
        let gap: Double

        init(_ c: TrendChart) {
            (times, values, bucket) = (c.times, c.values, c.bucket)
            end = (times.last ?? 1) + (c.bucket ?? 0)
            start = c.span.map { [end] in end - $0 } ?? times.first ?? 0
            top = Axis.top(c.top ?? values.max() ?? 1, binary: c.measure == .memory)
            gap = max(60, (end - start) / 240 * 4)
        }
        var width: Double { max(end - start, 1) }
        func x(_ i: Int) -> Double { min(1, max(0, (times[i] + (bucket ?? 0) / 2 - start) / width)) }
        func y(_ i: Int) -> Double { 1 - min(max(values[i] / top, 0), 1) }

        /// The value nearest to a place along the width, or nil where nothing was recorded.
        func index(at x: Double) -> Int? {
            guard !times.isEmpty else { return nil }
            let t = start + x * width - (bucket ?? 0) / 2
            let after = times.firstIndex { $0 >= t } ?? times.count - 1
            let i = after > 0 && t - times[after - 1] < times[after] - t ? after - 1 : after
            return bucket != nil || abs(times[i] - t) <= gap / 2 ? i : nil
        }
    }

    private struct Marks: Shape {
        enum Kind { case bars, line, area }
        let plot: Plot
        let kind: Kind

        func path(in r: CGRect) -> Path {
            func point(_ i: Int) -> CGPoint { CGPoint(x: plot.x(i) * r.width, y: 1 + (r.height - 2) * plot.y(i)) }
            guard plot.times.count > 1 else { return Path() }
            return Path { p in
                if let bucket = plot.bucket {
                    let slot = bucket / plot.width * r.width
                    let w = min(16, max(1, slot * 0.7))
                    for i in plot.times.indices where plot.values[i] > 0 {
                        let h = max(1, (r.height - 1) * (1 - plot.y(i)))
                        let radius = min(2, w / 3, h)
                        p.addPath(
                            UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius)
                                .path(in: CGRect(x: plot.x(i) * r.width - w / 2, y: r.height - h, width: w, height: h)))
                    }
                    return
                }
                var from = 0
                for i in plot.times.indices where i == plot.times.count - 1 || plot.times[i + 1] - plot.times[i] > plot.gap {
                    p.addLines((from...i).map(point))
                    if from == i { p.addLine(to: point(i)) }
                    if kind == .area {
                        p.addLine(to: CGPoint(x: point(i).x, y: r.height))
                        p.addLine(to: CGPoint(x: point(from).x, y: r.height))
                        p.closeSubpath()
                    }
                    from = i + 1
                }
            }
        }
    }
}

/// The reading under the pointer. A view of its own, so moving the pointer redraws nothing else.
private struct TrendPointer: View {
    let plot: TrendChart.Plot
    let measure: Measure
    let tint: Color
    @State private var pointer: Double?
    @State private var tip = CGSize.zero

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .topLeading) {
                Color.clear
                if let pointer, let i = plot.index(at: pointer) {
                    let x = plot.x(i) * g.size.width
                    let y = 1 + (g.size.height - 2) * plot.y(i)
                    Color.primary.opacity(0.35).frame(width: 1, height: g.size.height).offset(x: x - 0.5)
                    Circle().fill(tint).stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5)
                        .frame(width: 8, height: 8).offset(x: x - 4, y: y - 4)
                    HStack(spacing: 6) {
                        Text(time(plot.times[i])).foregroundStyle(.secondary)
                        Text(measure.text(plot.values[i])).fontWeight(.semibold).foregroundStyle(.primary)
                    }
                    .font(.caption.monospacedDigit()).fixedSize()
                    .modifier(TipStyle())
                    .onGeometryChange(for: CGSize.self) {
                        $0.size
                    } action: {
                        tip = $0
                    }
                    .offset(x: min(max(0, x - tip.width / 2), max(0, g.size.width - tip.width)), y: -tip.height - 3)
                    .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active(let p) = phase { pointer = p.x / max(1, g.size.width) } else { pointer = nil }
            }
        }
    }

    private func time(_ t: Double) -> String {
        let date = Date(timeIntervalSince1970: t)
        if let b = plot.bucket {
            return b >= 86400
                ? date.formatted(.dateTime.weekday().day().month())
                : "\(date.formatted(date: .omitted, time: .shortened)) – \(date.addingTimeInterval(b).formatted(date: .omitted, time: .shortened))"
        }
        if plot.width <= 400 { return date.formatted(date: .omitted, time: .standard) }
        return plot.width <= 3700
            ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.weekday().day().month().hour().minute())
    }
}

struct TipStyle: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(.horizontal, 8).padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .windowBackgroundColor)).shadow(
                    color: .black.opacity(0.25), radius: 5, y: 2)
            )
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
    }
}
