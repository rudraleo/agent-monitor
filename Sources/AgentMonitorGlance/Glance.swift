import Foundation
import SwiftUI

/// What the widget and Shortcuts need to know. The app keeps it in a small file, since a widget
/// may not open the history itself.
public struct Glance: Codable, Equatable, Sendable {
    public struct Item: Codable, Equatable, Hashable, Sendable {
        public var title: String, project: String, agent: String
        /// It asks for a permission or an answer, rather than having finished its turn.
        public var asks: Bool
        public init(title: String, project: String, agent: String, asks: Bool) {
            (self.title, self.project, self.agent, self.asks) = (title, project, agent, asks)
        }
    }
    public var at = Date.distantPast
    public var working = 0
    /// Sessions that wait for the user, those that ask something first.
    public var waiting: [Item] = []
    /// At list prices, plan usage included.
    public var costToday = 0.0
    /// The part of it that is charged by use.
    public var chargesToday = 0.0
    public var tokensToday = 0
    public init() {}

    /// A widget runs in a sandbox with a home of its own, so the real one is asked for.
    public static var file: URL {
        let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(fileURLWithPath: home + "/Library/Application Support/AgentMonitor/glance.json")
    }
    public static func read(_ url: URL = file) -> Glance? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Glance.self, from: $0) }
    }
    public func write(_ url: URL = file) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    /// The app writes at least once a minute, so anything older means it is not running.
    public func isCurrent(_ now: Date = Date()) -> Bool { abs(now.timeIntervalSince(at)) < 150 }
    public var shownCost: String { costToday.formatted(.currency(code: "USD").precision(.fractionLength(2))) }
    /// Whether the same sessions wait and work. Costs change all the time and are compared apart.
    public func isSame(as o: Glance) -> Bool {
        var a = self
        (a.at, a.costToday, a.chargesToday, a.tokensToday) = (o.at, o.costToday, o.chargesToday, o.tokensToday)
        return a == o
    }
}

/// The widget's content.
public struct GlanceView: View {
    let glance: Glance?, rows: Int
    let now: Date
    public init(_ glance: Glance?, rows: Int, now: Date = Date()) { (self.glance, self.rows, self.now) = (glance, rows, now) }

    public var body: some View {
        if let g = glance, g.isCurrent(now), g.working == 0, g.waiting.isEmpty {
            VStack(spacing: 4) {
                Text("No agent is running").font(.caption.weight(.medium))
                if g.costToday > 0 {
                    Text("\(g.costToday.formatted(.currency(code: "USD").precision(.fractionLength(2)))) today, list price").font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let g = glance, g.isCurrent(now) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    count(g.waiting.count, g.waiting.contains(where: \.asks) ? .red : .orange, "waiting")
                    count(g.working, .green, "working")
                    if rows > 0 {
                        Spacer(minLength: 0)
                        cost(g)
                    }
                }
                if rows > 0 {
                    ForEach(g.waiting.prefix(rows), id: \.self) { i in
                        HStack(spacing: 6) {
                            Circle().fill(i.asks ? .red : .orange).frame(width: 6, height: 6)
                            Text(i.title).font(.caption).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(i.project).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if g.waiting.isEmpty { Text("No agent is waiting for you.").font(.caption).foregroundStyle(.secondary) }
                    if g.waiting.count > rows { Text("\(g.waiting.count - rows) more").font(.caption2).foregroundStyle(.secondary) }
                    Spacer(minLength: 0)
                } else {
                    Spacer(minLength: 0)
                    cost(g)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            VStack(spacing: 4) {
                Text("Agent Monitor is not running").font(.caption.weight(.medium))
                Text("Open it to see your agents.").font(.caption2).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func count(_ n: Int, _ tint: Color, _ what: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(n.formatted()).font(.title2.weight(.semibold)).monospacedDigit().foregroundStyle(n > 0 ? tint : .secondary)
            Text(what).font(.caption2).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
    @ViewBuilder private func cost(_ g: Glance) -> some View {
        if g.costToday > 0 { costs(g) }
    }
    private func costs(_ g: Glance) -> some View {
        VStack(alignment: rows > 0 ? .trailing : .leading, spacing: 0) {
            Text(g.costToday, format: .currency(code: "USD").precision(.fractionLength(2))).font(.callout.weight(.medium)).monospacedDigit()
            Text("today, list price").font(.caption2).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
