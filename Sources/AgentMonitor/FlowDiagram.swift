import SwiftUI

struct FlowItem: Identifiable {
    var id: String { name }
    var name: String
    var value: Double
    var symbol: String
    var tint: Color

    /// The largest few, with the rest gathered into one entry so the shares still add up.
    static func top(_ items: [FlowItem], _ count: Int = 5) -> [FlowItem] {
        let sorted = items.filter { $0.value > 0 }.sorted { ($0.value, $1.name) > ($1.value, $0.name) }
        guard sorted.count > count + 1 else { return sorted }
        let rest = sorted.dropFirst(count)
        return sorted.prefix(count) + [
            FlowItem(
                name: "\(rest.count) others", value: rest.reduce(0) { $0 + $1.value }, symbol: "ellipsis.circle", tint: Palette.other)
        ]
    }
}

/// What comes in, what is in the middle, and where it goes. Line width follows the share.
/// Modelled on Mac Performance Monitor's energy flow (MIT, see THIRD_PARTY.md).
struct FlowDiagram: View {
    let sources: [FlowItem]
    let targets: [FlowItem]
    let symbol: String
    let title: String
    let detail: String

    private static let hub = CGSize(width: 128, height: 74)

    @Environment(\.panelFills) private var fills
    @State private var size = CGSize(width: 900, height: 160)
    /// Room for the names, giving way to the lines when the panel is narrow.
    private var side: CGFloat { min(170, max(112, size.width * 0.21)) }

    private var rows: Int { max(sources.count, targets.count, 2) }
    private var row: CGFloat { min(64, max(40, size.height / CGFloat(rows))) }

    private func y(_ i: Int, of n: Int, in height: CGFloat) -> CGFloat {
        height / 2 + (CGFloat(i) - CGFloat(n - 1) / 2) * row
    }
    private static func share(_ item: FlowItem, _ all: [FlowItem]) -> Double {
        item.value / max(all.reduce(0) { $0 + $1.value }, .leastNonzeroMagnitude)
    }

    var body: some View {
        let height = CGFloat(rows) * 40
        ZStack {
            Canvas { context, size in
                let left = size.width / 2 - Self.hub.width / 2
                let right = size.width / 2 + Self.hub.width / 2
                func draw(_ items: [FlowItem], from edge: CGFloat, to hub: CGFloat) {
                    let middle = (edge + hub) / 2
                    for (i, item) in items.enumerated() {
                        let y = y(i, of: items.count, in: size.height)
                        var p = Path()
                        p.move(to: CGPoint(x: edge, y: y))
                        p.addCurve(
                            to: CGPoint(x: hub, y: size.height / 2), control1: CGPoint(x: middle, y: y),
                            control2: CGPoint(x: middle, y: size.height / 2))
                        context.stroke(p, with: .color(item.tint.opacity(0.55)), lineWidth: 1.5 + 8 * Self.share(item, items))
                    }
                }
                draw(sources, from: side, to: left)
                draw(targets, from: size.width - side, to: right)
            }
            HStack(spacing: 0) {
                column(sources, trailing: true)
                Spacer(minLength: 0)
                VStack(spacing: 2) {
                    Image(systemName: symbol).font(.title3)
                    Text(title).font(.callout.weight(.semibold)).monospacedDigit().minimumScaleFactor(0.7)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                .lineLimit(1).padding(.horizontal, 6)
                .frame(width: Self.hub.width, height: Self.hub.height)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .windowBackgroundColor)))
                .background(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.18)))
                Spacer(minLength: 0)
                column(targets, trailing: false)
            }
        }
        .frame(minHeight: height, maxHeight: fills ? .infinity : height)
        .onGeometryChange(for: CGSize.self) {
            $0.size
        } action: {
            size = $0
        }
    }

    private func column(_ items: [FlowItem], trailing: Bool) -> some View {
        VStack(spacing: 0) {
            ForEach(items) { item in
                HStack(spacing: 8) {
                    if !trailing { Image(systemName: item.symbol).foregroundStyle(item.tint).frame(width: 18) }
                    VStack(alignment: trailing ? .trailing : .leading, spacing: 1) {
                        Text(item.name).font(.caption.weight(.medium)).truncationMode(.middle).help(item.name)
                        Text(
                            Self.share(item, items) < 0.01
                                ? "Under 1%" : Self.share(item, items).formatted(.percent.precision(.fractionLength(0)))
                        )
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    if trailing { Image(systemName: item.symbol).foregroundStyle(item.tint).frame(width: 18) }
                }
                .frame(width: side - 8, height: row, alignment: trailing ? .trailing : .leading)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(width: side, alignment: trailing ? .leading : .trailing)
    }
}
