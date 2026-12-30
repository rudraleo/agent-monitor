import Foundation

public enum AlertKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case needsYou, waiting, stuck, failures, cpu, memory, context, tokens, cost, budget, planLimit, loop, clash, risky, weekly
    public var id: String { rawValue }
    /// Off until someone turns them on.
    static let optional: Set<AlertKind> = [.waiting, .tokens, .clash, .risky, .weekly]

    /// How long a reading must stay over its limit before it counts.
    var hold: TimeInterval {
        switch self {
        case .cpu: 300
        case .memory, .stuck: 60
        case .needsYou, .waiting, .failures, .context, .tokens, .cost, .budget, .planLimit, .loop, .risky, .weekly: 0
        case .clash: 30
        }
    }
    /// The soonest the same subject can raise the same alert again.
    var cooldown: TimeInterval { [.tokens, .budget, .planLimit, .weekly].contains(self) ? .infinity : self == .cost ? 86400 : 3600 }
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
    public var budgets: [Budget] = []
    /// Percent of a plan's allowance.
    public var planPercent = 90.0
    /// The same call failing this many times within `failureWindow`.
    public var loopCount = 4.0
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
        budgets = try c.decodeIfPresent([Budget].self, forKey: .budgets) ?? []
        planPercent = try c.decodeIfPresent(Double.self, forKey: .planPercent) ?? planPercent
        loopCount = try c.decodeIfPresent(Double.self, forKey: .loopCount) ?? loopCount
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
        case .budget: 100
        case .planLimit: planPercent
        case .loop: loopCount
        case .clash, .risky, .weekly: 1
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
    /// The alert's words, for kinds that need more than a value.
    var text: (title: String, body: String)?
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
            // Risky calls that go on would otherwise keep one episode open, and be told only once.
            if !e.fired || r.kind == .risky, rested, now.timeIntervalSince(e.since) >= r.kind.hold {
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
        case .budget: "Budget reached"
        case .planLimit: "Plan limit close"
        case .loop: "\(name) may be going in circles"
        case .clash: "\(name) shares its folder"
        case .risky: "\(name) did something risky"
        case .weekly: "Your week with agents"
        }
    }

    /// An invented alert that shows what one of this kind looks like.
    public static func example(_ k: AlertKind, settings s: AlertSettings) -> FiredAlert {
        if k == .budget {
            var b = Budget()
            b.amount = 200
            return describe(reading(BudgetState(budget: b, spent: 204, projected: 260, period: b.interval(.now)))!, settings: s, now: .now)
        }
        if k == .planLimit {
            return describe(
                reading(PlanLimit(client: .claudeCode, minutes: 300, used: max(s.planPercent, 1), resets: .now + 3600, at: .now)),
                settings: s, now: .now)
        }
        if k == .loop {
            return describe(
                reading(LoopSign(count: Int(s.loopCount), what: "npm test"), key: "example", name: "Fix the login page"), settings: s,
                now: .now)
        }
        if k == .risky {
            return describe(
                reading(kind: .deletes, what: "rm -rf ~/Projects/shop", key: "example", name: "Fix the login page"), settings: s, now: .now)
        }
        if k == .weekly {
            var w = WeekSummary(start: .now.addingTimeInterval(-7 * 86400))
            (w.cost, w.before, w.sessions, w.calls, w.failed, w.projects) = (
                182.4, 154.6, 23, 1840, 31, [("shop", 96.1), ("weather-map", 51.3)]
            )
            return describe(reading(w), settings: s, now: .now)
        }
        if k == .clash {
            var r = AlertReading(kind: k, key: "example", name: "Fix the login page", session: "claudeCode:example", value: 1)
            r.text = clashText("Fix the login page", "Add a sign-up form", "shop")
            return describe(r, settings: s, now: .now)
        }
        let r = AlertReading(
            kind: k, key: "example", name: "Fix the login page", session: k == .cost ? nil : "claudeCode:example",
            value: k == .needsYou ? 0 : s.limit(k))
        return describe(r, settings: s, now: .now)
    }

    private static func describe(_ r: AlertReading, settings s: AlertSettings, now: Date) -> FiredAlert {
        func n(_ v: Double, _ digits: Int = 0) -> String { v.formatted(.number.precision(.fractionLength(0...digits))) }
        let (title, body): (String, String) =
            switch r.kind {
            case .cpu:
                (
                    headline(.cpu, r.name),
                    "\(n(r.value))% of one core, over your \(n(s.cpuPercent))% limit for \(n(r.kind.hold / 60)) minutes."
                )
            case .memory: (headline(.memory, r.name), "\(n(r.value, 1)) GB, over your \(n(s.memoryGB, 1)) GB limit.")
            case .context:
                (
                    headline(.context, r.name),
                    "Its context is \(n(r.value))% of the way to its limit. Wrap up or start a new session to keep the details."
                )
            case .cost:
                s.costIncludesPlan == true
                    ? (
                        "Agents have used $\(n(r.value, 2)) today at API prices",
                        "Your daily limit is $\(n(s.dailyCost, 2)). Usage covered by a plan is included."
                    )
                    : (
                        "API charges have reached $\(n(r.value, 2)) today",
                        "Your daily limit is $\(n(s.dailyCost, 2)), estimated at list prices."
                    )
            case .stuck:
                (headline(.stuck, r.name), "It is marked as working but has done nothing for \(n(r.value.rounded(.down))) minutes.")
            case .failures:
                (headline(.failures, r.name), "\(n(r.value)) calls failed in the last \(n(AlertSettings.failureWindow / 60)) minutes.")
            case .waiting: (headline(.waiting, r.name), "It has been your turn for \(n(r.value.rounded(.down))) minutes.")
            case .tokens:
                (
                    headline(.tokens, r.name),
                    "\(n(r.value, 1)) million tokens, over your limit of \(n(s.tokenMillions, 1)) million for one session."
                )
            case .budget, .planLimit, .loop, .clash, .risky, .weekly: r.text ?? (headline(r.kind, r.name), "")
            case .needsYou: (r.name, "")
            }
        return FiredAlert(ts: now, kind: r.kind, key: r.key, session: r.session, title: title, body: body)
    }

    /// Once when a budget is used up, and once before that when the pace leads past it.
    static func reading(_ b: BudgetState) -> AlertReading? {
        func money(_ v: Double) -> String {
            v.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")).precision(.fractionLength(0...2)))
        }
        // Early in a period, one busy day would look like a trend.
        let far = Date.now.timeIntervalSince(b.period.start) > b.period.duration * 0.2 || b.fraction > 0.5
        guard b.isOver || (b.willGoOver && far) else { return nil }
        let name =
            b.budget.name == "Everything"
            ? "Your \(b.budget.period.label.lowercased()) budget" : "\(b.budget.period.label) budget for \(b.budget.name)"
        var r = AlertReading(
            kind: .budget, key: "\(b.id)-\(Int(b.period.start.timeIntervalSince1970))-\(b.budget.amount)-\(b.isOver ? "over" : "pace")",
            name: name, session: nil, value: 100)
        r.text =
            b.isOver
            ? ("\(name) is used up", "\(money(b.spent)) of \(money(b.budget.amount)) \(b.budget.period.noun), estimated at list prices.")
            : (
                "\(name) may run out",
                "\(money(b.spent)) of \(money(b.budget.amount)) so far. At the pace of the last 7 days it comes to \(money(b.projected))."
            )
        return r
    }

    static func reading(_ l: LoopSign, key: String, name: String) -> AlertReading {
        var r = AlertReading(kind: .loop, key: key, name: name, session: key, value: Double(l.count))
        let what = l.what.count > 80 ? l.what.prefix(80) + "…" : l.what
        r.text = (
            headline(.loop, name),
            l.isEdit
                ? "It has edited \(what) at least \(l.count * 2) times in 10 minutes while calls kept failing."
                : "The same call has failed \(l.count) times in 10 minutes: \(what)"
        )
        return r
    }
    static func clashText(_ a: String, _ b: String, _ folder: String) -> (title: String, body: String) {
        (
            "Two agents are working in \(folder)",
            "“\(a)” and “\(b)” can overwrite each other's changes. A git worktree for each keeps them apart."
        )
    }

    /// One alert an hour for each session and kind of risk, as an agent often makes the same call many times.
    static func reading(kind: Risk.Kind, what: String, key: String, name: String) -> AlertReading {
        var r = AlertReading(kind: .risky, key: "\(key)-\(kind.rawValue)", name: name, session: key, value: 1)
        r.text = (headline(.risky, name), "\(kind.label): \(what.count > 120 ? what.prefix(120) + "…" : what)")
        return r
    }
    static func reading(_ w: WeekSummary) -> AlertReading {
        // The date and not the moment, which is another one in another time zone.
        let date = Calendar.current.dateComponents([.year, .month, .day], from: w.start)
        let day = [date.year, date.month, date.day]
        var r = AlertReading(kind: .weekly, key: day.map { "\($0 ?? 0)" }.joined(separator: "-"), name: "", session: nil, value: 1)
        r.text = (w.title, w.body)
        return r
    }

    static func reading(_ l: PlanLimit) -> AlertReading {
        var r = AlertReading(
            kind: .planLimit, key: "\(l.id)-\(Int(l.resets.timeIntervalSince1970 / 600))", name: l.client.name, session: nil, value: l.used)
        let when = l.resets.formatted(date: Calendar.current.isDateInToday(l.resets) ? .omitted : .abbreviated, time: .shortened)
        r.text = (
            "\(l.client.name) has used \(Int(l.used.rounded(.down)))% of its plan limit",
            "The \(l.window) limit resets \(Calendar.current.isDateInToday(l.resets) ? "at" : "on") \(when)."
        )
        return r
    }

    /// Turns the current state into readings. CPU and memory are summed over an agent
    /// process and everything it started. `failures` is the recent count per session.
    /// While old history is still being read, sessions look quieter than they are, so
    /// `historyIsCurrent` holds back the stuck alert.
    public static func readings(
        sessions: [SessionRow], processes: [AgentProcess], costToday: BillingSplit, settings: AlertSettings,
        failures: [String: Int] = [:], loops: [String: LoopSign] = [:], budgets: [BudgetState] = [], limits: [PlanLimit] = [],
        risks: [RiskRow] = [], week: WeekSummary? = nil, historyIsCurrent: Bool = true, now: Date = Date()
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
            out.append(
                AlertReading(
                    kind: .memory, key: key, name: name, session: session?.id,
                    value: Double(group.reduce(0) { $0 + $1.memory }) / 1_073_741_824))
        }
        // A session left alone for an hour will not compact, so it is not worth repeating.
        for s in sessions where s.status != .ended && s.contextLimit > 0 && now.timeIntervalSince(s.lastActivity) < 3600 {
            out.append(
                AlertReading(
                    kind: .context, key: s.id, name: s.title, session: s.id, value: Double(s.contextTokens) / Double(s.contextLimit) * 100))
        }
        for s in sessions where s.status != .ended {
            let loop = loops[s.id]
            if let loop { out.append(reading(loop, key: s.id, name: s.title)) }
            // One alert is enough when both are about the same calls.
            let told = settings.enabled.contains(.loop) && Double(loop?.count ?? 0) >= settings.loopCount
            if !told, let n = failures[s.id] {
                out.append(AlertReading(kind: .failures, key: s.id, name: s.title, session: s.id, value: Double(n)))
            }
            let quiet = now.timeIntervalSince(s.lastActivity) / 60
            // Told once for each time it stops. A session left alone for long is not worth starting on.
            if s.status == .idle || s.status == .needsYou, quiet < settings.waitingMinutes + 60 {
                out.append(
                    AlertReading(
                        kind: .waiting, key: "\(s.id)-\(Int(s.lastActivity.timeIntervalSince1970))", name: s.title, session: s.id,
                        value: quiet))
            }
            if quiet < 60 {
                out.append(
                    AlertReading(
                        kind: .tokens, key: "\(s.id)-\(settings.tokenMillions)", name: s.title, session: s.id,
                        value: Double(s.totalTokens) / 1e6))
            }
            // Only a status the agent reports itself can disagree with its silence.
            guard historyIsCurrent, s.status == .working, !s.statusIsEstimated, let pid = s.pid else { continue }
            // A long build or test run is quiet too, but something it started is using the CPU.
            let children = processes.reduce(0) { $0 + ($1.root == pid && $1.pid != pid ? $1.cpu : 0) }
            guard children < 10 else { continue }
            out.append(
                AlertReading(kind: .stuck, key: s.id, name: s.title, session: s.id, value: now.timeIntervalSince(s.lastActivity) / 60))
        }
        for (a, b) in Clash.pairs(sessions) {
            var r = AlertReading(kind: .clash, key: "\(a.id)|\(b.id)", name: b.title, session: b.id, value: 1)
            r.text = clashText(a.title, b.title, b.project)
            out.append(r)
        }
        out += risks.map { reading(kind: $0.kind, what: $0.what, key: $0.session, name: $0.sessionTitle) }
        if historyIsCurrent, let week { out.append(reading(week)) }
        out += budgets.compactMap { reading($0) } + limits.filter { $0.resets > now }.map { reading($0) }
        // A new day or a changed limit is a new subject, so it can alert again.
        let day = Calendar.current.dateComponents([.year, .month, .day], from: now)
        out.append(
            AlertReading(
                kind: .cost,
                key: "\(day.year!)-\(day.month!)-\(day.day!)-\(settings.dailyCost)\(settings.costIncludesPlan == true ? "-all" : "")",
                name: "", session: nil,
                value: settings.costIncludesPlan == true ? costToday.total : costToday.total - costToday.subscription))
        return out
    }
}
