import Foundation

public enum AlertKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case needsYou, waiting, stuck, failures, cpu, memory, context, tokens, cost
    public var id: String { rawValue }
    /// Off until someone turns them on.
    static let optional: Set<AlertKind> = [.waiting, .tokens]

    /// How long a reading must stay over its limit before it counts.
    var hold: TimeInterval {
        switch self {
        case .cpu: 300
        case .memory, .stuck: 60
        case .needsYou, .waiting, .failures, .context, .tokens, .cost: 0
        }
    }
    /// The soonest the same subject can raise the same alert again.
    var cooldown: TimeInterval { self == .tokens ? .infinity : self == .cost ? 86400 : 3600 }
}

public struct AlertSettings: Codable, Equatable, Sendable {
    public var enabled = Set(AlertKind.allCases).subtracting(AlertKind.optional)
    /// Percent of one core, for an agent and everything it started.
    public var cpuPercent = 200.0
    public var memoryGB = 4.0
    /// Percent of the point where the agent compacts.
    public var contextPercent = 90.0
    public var dailyCost = 200.0
    /// Whether the cost alert counts plan usage too, at API prices. Optional so that
    /// settings saved before this existed still load.
    public var costIncludesPlan: Bool?
    /// Minutes without a sign of life from a working session.
    public var stuckMinutes = 15.0
    /// Failed calls within `failureWindow`.
    public var failureCount = 5.0
    /// Minutes since a session last did anything, while it is the user's turn.
    public var waitingMinutes = 30.0
    /// Millions of tokens in one session, cached ones included.
    public var tokenMillions = 100.0
    public static let failureWindow: TimeInterval = 600
    /// The kinds that existed when this was saved, so a new kind starts switched on.
    private var known: Set<AlertKind>? = Set(AlertKind.allCases)
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let old: Set<AlertKind> = [.needsYou, .cpu, .memory, .context, .cost]
        let known = try c.decodeIfPresent(Set<AlertKind>.self, forKey: .known) ?? old
        if let e = try c.decodeIfPresent(Set<AlertKind>.self, forKey: .enabled) {
            enabled = e.union(Set(AlertKind.allCases).subtracting(known).subtracting(AlertKind.optional))
        }
        cpuPercent = try c.decodeIfPresent(Double.self, forKey: .cpuPercent) ?? cpuPercent
        memoryGB = try c.decodeIfPresent(Double.self, forKey: .memoryGB) ?? memoryGB
        contextPercent = try c.decodeIfPresent(Double.self, forKey: .contextPercent) ?? contextPercent
        dailyCost = try c.decodeIfPresent(Double.self, forKey: .dailyCost) ?? dailyCost
        costIncludesPlan = try c.decodeIfPresent(Bool.self, forKey: .costIncludesPlan)
        stuckMinutes = try c.decodeIfPresent(Double.self, forKey: .stuckMinutes) ?? stuckMinutes
        failureCount = try c.decodeIfPresent(Double.self, forKey: .failureCount) ?? failureCount
        waitingMinutes = try c.decodeIfPresent(Double.self, forKey: .waitingMinutes) ?? waitingMinutes
        tokenMillions = try c.decodeIfPresent(Double.self, forKey: .tokenMillions) ?? tokenMillions
    }

    func limit(_ k: AlertKind) -> Double {
        switch k {
        case .cpu: cpuPercent
        case .memory: memoryGB
        case .context: contextPercent
        case .cost: dailyCost
        case .stuck: stuckMinutes
        case .failures: failureCount
        case .waiting: waitingMinutes
        case .tokens: tokenMillions
        case .needsYou: .infinity
        }
    }
}

public struct AlertReading: Sendable {
    public var kind: AlertKind
    /// What the reading is about. A new key is a new subject.
    public var key: String
    public var name: String
    public var session: String?
    public var value: Double
}

public struct FiredAlert: Identifiable, Sendable, Hashable {
    public var id: String { "\(kind.rawValue):\(key):\(ts.timeIntervalSince1970)" }
    public var ts: Date
    public var kind: AlertKind
    public var key: String
    public var session: String?
    public var title: String
    public var body: String
    /// Its place in the store, once saved.
    public var row: Int64?
    public var seen = false

    public init(ts: Date, kind: AlertKind, key: String, session: String?, title: String, body: String) {
        self.ts = ts
        self.kind = kind
        self.key = key
        self.session = session
        self.title = title
        self.body = body
    }
}

/// Decides when a reading deserves an alert: once per episode, not once per sample.
public struct AlertEngine: Sendable {
    private struct Episode { var since: Date, lastOver: Date, fired = false }
    /// A dip shorter than this does not end an episode.
    private static let grace: TimeInterval = 30

    private var episodes: [String: Episode] = [:]
    private var lastFired: [String: Date]

    /// `lastFired` comes from the store, so restarting the app does not repeat alerts.
    public init(lastFired: [String: Date] = [:]) { self.lastFired = lastFired }

    public static func id(_ kind: AlertKind, _ key: String) -> String { "\(kind.rawValue):\(key)" }

    public mutating func evaluate(_ readings: [AlertReading], settings: AlertSettings, now: Date = Date()) -> [FiredAlert] {
        var fired: [FiredAlert] = []
        for r in readings where settings.enabled.contains(r.kind) && r.value >= settings.limit(r.kind) {
            let id = Self.id(r.kind, r.key)
            var e = episodes[id] ?? Episode(since: now, lastOver: now)
            e.lastOver = now
            let rested = lastFired[id].map { now.timeIntervalSince($0) >= r.kind.cooldown } ?? true
            if !e.fired, rested, now.timeIntervalSince(e.since) >= r.kind.hold {
                e.fired = true
                lastFired[id] = now
                fired.append(Self.describe(r, settings: settings, now: now))
            }
            episodes[id] = e
        }
        episodes = episodes.filter { now.timeIntervalSince($0.value.lastOver) <= Self.grace }
        return fired
    }

    /// The alert in a few words, for the kinds that are about one agent.
    static func headline(_ k: AlertKind, _ name: String) -> String {
        switch k {
        case .needsYou: "\(name) needs you"
        case .stuck: "\(name) may be stuck"
        case .failures: "\(name) keeps failing"
        case .cpu: "\(name) is using a lot of CPU"
        case .memory: "\(name) is using a lot of memory"
        case .context: "\(name) is close to compacting"
        case .waiting: "\(name) is waiting for you"
        case .tokens: "\(name) has used a lot of tokens"
        case .cost: "Daily cost limit reached"
        }
    }

    /// An invented alert that shows what one of this kind looks like.
    public static func example(_ k: AlertKind, settings s: AlertSettings) -> FiredAlert {
        let r = AlertReading(kind: k, key: "example", name: "Fix the login page", session: k == .cost ? nil : "claudeCode:example", value: k == .needsYou ? 0 : s.limit(k))
        return describe(r, settings: s, now: .now)
    }

    private static func describe(_ r: AlertReading, settings s: AlertSettings, now: Date) -> FiredAlert {
        func n(_ v: Double, _ digits: Int = 0) -> String { v.formatted(.number.precision(.fractionLength(0...digits))) }
        let (title, body): (String, String) = switch r.kind {
        case .cpu: (headline(.cpu, r.name), "\(n(r.value))% of one core, over your \(n(s.cpuPercent))% limit for \(n(r.kind.hold / 60)) minutes.")
        case .memory: (headline(.memory, r.name), "\(n(r.value, 1)) GB, over your \(n(s.memoryGB, 1)) GB limit.")
        case .context: (headline(.context, r.name), "Its context is \(n(r.value))% of the way to its limit. Wrap up or start a new session to keep the details.")
        case .cost: s.costIncludesPlan == true
            ? ("Agents have used $\(n(r.value, 2)) today at API prices", "Your daily limit is $\(n(s.dailyCost, 2)). Usage covered by a plan is included.")
            : ("API charges have reached $\(n(r.value, 2)) today", "Your daily limit is $\(n(s.dailyCost, 2)), estimated at list prices.")
        case .stuck: (headline(.stuck, r.name), "It is marked as working but has done nothing for \(n(r.value.rounded(.down))) minutes.")
        case .failures: (headline(.failures, r.name), "\(n(r.value)) calls failed in the last \(n(AlertSettings.failureWindow / 60)) minutes.")
        case .waiting: (headline(.waiting, r.name), "It has been your turn for \(n(r.value.rounded(.down))) minutes.")
        case .tokens: (headline(.tokens, r.name), "\(n(r.value, 1)) million tokens, over your limit of \(n(s.tokenMillions, 1)) million for one session.")
        case .needsYou: (r.name, "")
        }
        return FiredAlert(ts: now, kind: r.kind, key: r.key, session: r.session, title: title, body: body)
    }

    /// Turns the current state into readings. CPU and memory are summed over an agent
    /// process and everything it started. `failures` is the recent count per session.
    /// While old history is still being read, sessions look quieter than they are, so
    /// `historyIsCurrent` holds back the stuck alert.
    public static func readings(
        sessions: [SessionRow], processes: [AgentProcess], costToday: BillingSplit, settings: AlertSettings,
        failures: [String: Int] = [:], historyIsCurrent: Bool = true, now: Date = Date()
    ) -> [AlertReading] {
        let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [AlertReading] = []
        for (root, group) in Dictionary(grouping: processes, by: \.root) {
            guard let head = group.first(where: { $0.pid == root }) else { continue }
            let session = head.session.flatMap { byID[$0] }
            let name = session?.title ?? head.client.name
            // The start time keeps a reused process id from inheriting an old alert.
            let key = "\(root)-\(Int(head.started.timeIntervalSince1970))"
            out.append(AlertReading(kind: .cpu, key: key, name: name, session: session?.id, value: group.reduce(0) { $0 + $1.cpu }))
            out.append(AlertReading(kind: .memory, key: key, name: name, session: session?.id, value: Double(group.reduce(0) { $0 + $1.memory }) / 1_073_741_824))
        }
        // A session left alone for an hour will not compact, so it is not worth repeating.
        for s in sessions where s.status != .ended && s.contextLimit > 0 && now.timeIntervalSince(s.lastActivity) < 3600 {
            out.append(AlertReading(kind: .context, key: s.id, name: s.title, session: s.id, value: Double(s.contextTokens) / Double(s.contextLimit) * 100))
        }
        for s in sessions where s.status != .ended {
            if let n = failures[s.id] { out.append(AlertReading(kind: .failures, key: s.id, name: s.title, session: s.id, value: Double(n))) }
            let quiet = now.timeIntervalSince(s.lastActivity) / 60
            // Told once for each time it stops. A session left alone for long is not worth starting on.
            if s.status == .idle || s.status == .needsYou, quiet < settings.waitingMinutes + 60 {
                out.append(AlertReading(kind: .waiting, key: "\(s.id)-\(Int(s.lastActivity.timeIntervalSince1970))", name: s.title, session: s.id, value: quiet))
            }
            if quiet < 60 { out.append(AlertReading(kind: .tokens, key: "\(s.id)-\(settings.tokenMillions)", name: s.title, session: s.id, value: Double(s.totalTokens) / 1e6)) }
            // Only a status the agent reports itself can disagree with its silence.
            guard historyIsCurrent, s.status == .working, !s.statusIsEstimated, let pid = s.pid else { continue }
            // A long build or test run is quiet too, but something it started is using the CPU.
            let children = processes.reduce(0) { $0 + ($1.root == pid && $1.pid != pid ? $1.cpu : 0) }
            guard children < 10 else { continue }
            out.append(AlertReading(kind: .stuck, key: s.id, name: s.title, session: s.id, value: now.timeIntervalSince(s.lastActivity) / 60))
        }
        // A new day or a changed limit is a new subject, so it can alert again.
        let day = Calendar.current.dateComponents([.year, .month, .day], from: now)
        out.append(AlertReading(
            kind: .cost, key: "\(day.year!)-\(day.month!)-\(day.day!)-\(settings.dailyCost)\(settings.costIncludesPlan == true ? "-all" : "")", name: "", session: nil,
            value: settings.costIncludesPlan == true ? costToday.total : costToday.api))
        return out
    }
}
