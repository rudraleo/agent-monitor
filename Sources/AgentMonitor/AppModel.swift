import AgentMonitorCore
import AgentMonitorGlance
import SwiftUI
import WidgetKit

/// Owns the background work. Indexing and sampling run on their own queues;
/// views read the published values and query the store for anything deeper.
@MainActor @Observable final class AppModel {
    private(set) var sessions: [SessionRow] = []
    private(set) var processes: [AgentProcess] = []
    private(set) var today = Store.Totals()
    @ObservationIgnored private var glance = Glance()
    private(set) var todayBilling = BillingSplit()
    private(set) var account: ClaudeAccount?
    /// The last hour, one point every ten seconds.
    private(set) var recent: [ResourceSample] = []
    /// The last five minutes for each agent application.
    private(set) var byClient: [AgentClient: [ResourceSample]] = [:]
    private(set) var now = ResourceSample(ts: .now, cpu: 0, memory: 0, watts: 0)
    private(set) var progress = Indexer.Progress()
    private(set) var error: String?
    private(set) var alertError: String?
    /// Goes up whenever new transcript rows are stored, so views know to query again.
    private(set) var revision = 0
    /// Open sessions that are working, and that wait for an answer.
    private(set) var working = 0
    private(set) var asking = 0

    // MARK: Pace

    /// Counts changes to the history, seen by views or not.
    @ObservationIgnored private var changes = 0
    @ObservationIgnored private var viewsAreBehind = false

    /// Whether any window or the menu bar panel can be seen. The menu bar icon itself doesn't count.
    var isWatched: Bool {
        ProcessInfo.processInfo.environment["AGENTMON_SNAPSHOT"] != nil || ProcessInfo.processInfo.environment["AGENTMON_PAGE"] != nil
            || NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) && !$0.className.contains("StatusBar") }
    }
    /// Two seconds, or six when nobody is looking. Permission alerts come through the hook and don't wait for this.
    private func pause() async {
        for _ in 0..<3 {
            try? await Task.sleep(for: .seconds(2), tolerance: .milliseconds(300))
            if isWatched { return }
        }
    }
    private func historyChanged() {
        changes += 1
        if isWatched { revision += 1 } else { viewsAreBehind = true }
    }

    /// The model that holds each colour position, saved so colours survive a restart.
    private(set) var colorSlots = UserDefaults.standard.stringArray(forKey: "modelColors") ?? []

    /// Goes up when an alert fires or is marked as seen, so the history list reloads.
    private(set) var alertsChanged = 0
    private(set) var unseenAlerts = 0
    /// The last seven days, checked once a minute.
    private(set) var health: [HealthCheck] = []
    /// Agents whose files may no longer be read in full, without those the user has hidden.
    var formatNotices: [FormatNotice] { allFormatNotices.filter { !hiddenNotices.contains($0.id) } }
    var allFormatNotices: [FormatNotice] { FormatNotice.merged(missing + progress.unread.filter { $0.at >= Self.formatsSince }) }
    private var missing: [FormatNotice] = []
    private var hiddenNotices = isTestRun ? [] : UserDefaults.standard.stringArray(forKey: "hiddenFormatNotices") ?? []
    func hide(_ n: FormatNotice) {
        hiddenNotices = Array((hiddenNotices + [n.id]).suffix(50))
        if !Self.isTestRun { UserDefaults.standard.set(hiddenNotices, forKey: "hiddenFormatNotices") }
    }
    nonisolated static let version = BuildInfo.current.version
    /// When this version first ran. What an earlier one couldn't read says nothing about this one.
    private static let firstRun: Date = {
        guard !isTestRun else { return .distantPast }
        let d = UserDefaults.standard
        if d.string(forKey: "formatsVersion") != version {
            d.set(version, forKey: "formatsVersion")
            d.set(Date.now, forKey: "formatsSince")
        }
        return d.object(forKey: "formatsSince") as? Date ?? .distantPast
    }()
    private static var formatsSince: Date { max(firstRun, .now.addingTimeInterval(-7 * 86400)) }

    // MARK: New versions

    /// Off until someone turns it on, because it asks a server.
    var looksForUpdates = UserDefaults.standard.bool(forKey: "looksForUpdates") {
        didSet { if !Self.isTestRun { UserDefaults.standard.set(looksForUpdates, forKey: "looksForUpdates") } }
    }
    /// Kept, so it is still shown after the app was opened again.
    private(set) var newRelease = AppModel.savedRelease() {
        didSet { if !Self.isTestRun { UserDefaults.standard.set(try? JSONEncoder().encode(newRelease), forKey: "newRelease") } }
    }
    private static func savedRelease() -> Release? {
        guard !isTestRun, let d = UserDefaults.standard.data(forKey: "newRelease"), let r = try? JSONDecoder().decode(Release.self, from: d)
        else { return nil }
        return r.isNewer(than: version) ? r : nil
    }
    /// One that was hidden is shown again when someone asks.
    @discardableResult func lookForUpdate(showsHidden: Bool = true) async throws -> Release {
        let r = try await Release.fetch()
        if !Self.isTestRun { UserDefaults.standard.set(Date.now, forKey: "lookedForUpdates") }
        newRelease =
            r.isNewer(than: Self.version) && (showsHidden || UserDefaults.standard.string(forKey: "hiddenRelease") != r.version) ? r : nil
        return r
    }
    func hide(_ r: Release) {
        UserDefaults.standard.set(r.version, forKey: "hiddenRelease")
        newRelease = nil
    }
    private func lookForUpdateDaily() async {
        guard looksForUpdates, !Self.isTestRun,
            (UserDefaults.standard.object(forKey: "lookedForUpdates") as? Date ?? .distantPast).timeIntervalSinceNow < -86400
        else { return }
        _ = try? await lookForUpdate(showsHidden: false)
    }

    /// The same for the agents, which npm is asked about. Off until someone turns it on.
    var looksForAgentVersions = UserDefaults.standard.bool(forKey: "looksForAgentVersions") {
        didSet {
            guard looksForAgentVersions != oldValue else { return }
            if !looksForAgentVersions { onlineVersions = [:] }
            if !Self.isTestRun { UserDefaults.standard.set(looksForAgentVersions, forKey: "looksForAgentVersions") }
            saveOnlineVersions()
        }
    }
    private(set) var onlineVersions: [AgentClient: String] = AppModel.savedVersions() {
        didSet { compareVersions() }
    }
    private static func savedVersions() -> [AgentClient: String] {
        guard !isTestRun, UserDefaults.standard.bool(forKey: "looksForAgentVersions") else { return [:] }
        let saved = UserDefaults.standard.dictionary(forKey: "onlineVersions") as? [String: String] ?? [:]
        return Dictionary(uniqueKeysWithValues: saved.compactMap { k, v in AgentClient(rawValue: k).map { ($0, v) } })
    }
    private func saveOnlineVersions() {
        guard !Self.isTestRun else { return }
        let versions = looksForAgentVersions ? onlineVersions : [:]
        UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: versions.map { ($0.key.rawValue, $0.value) }), forKey: "onlineVersions")
    }
    /// The agents used on this Mac that npm knows, so it hears of no other.
    var publishedAgents: [AgentClient] {
        AgentClient.allCases.filter { c in
            AgentVersions.isPublished(c) && (installedVersions[c] != nil || sessions.contains { $0.client == c })
        }
    }
    func lookForAgentVersions() async throws {
        let found = try await AgentVersions.online(Set(publishedAgents))
        onlineVersions.merge(found) { _, new in new }
        saveOnlineVersions()
        if looksForAgentVersions, !Self.isTestRun { UserDefaults.standard.set(Date.now, forKey: "lookedForAgentVersions") }
    }
    private func lookForAgentVersionsDaily() async {
        guard looksForAgentVersions, !Self.isTestRun,
            (UserDefaults.standard.object(forKey: "lookedForAgentVersions") as? Date ?? .distantPast).timeIntervalSinceNow < -86400
        else { return }
        try? await lookForAgentVersions()
    }

    // MARK: Marks and cleanup

    func togglePin(_ s: SessionRow) {
        var m = s.mark
        m.pinned.toggle()
        setMark(m, s.id)
    }
    func setMark(_ m: SessionMark, _ session: String) {
        // Shown at once; the next look at the history has it too.
        newMarks[session] = m
        sessions = withNewMarks(sessions)
        Task {
            guard let store else { return }
            do { try await offMainThrowing { try store.setMark(m, session: session) } } catch {
                self.error = "This could not be saved: \(error.localizedDescription)"
            }
        }
    }
    /// Marks set since the app was opened. A list read a moment before one was set still has the old one.
    @ObservationIgnored private var newMarks: [String: SessionMark] = [:]
    private func withNewMarks(_ rows: [SessionRow]) -> [SessionRow] {
        newMarks.isEmpty
            ? rows
            : rows.map { s in
                var s = s
                s.mark = newMarks[s.id] ?? s.mark
                return s
            }
    }
    var openSessions: Set<String> { Set(sessions.filter { $0.status != .ended }.map(\.id)) }
    private(set) var isDeletingHistory = false
    /// Returns what went wrong, if anything.
    func deleteHistory(before date: Date) async -> String? {
        guard let store else { return nil }
        isDeletingHistory = true
        defer { isDeletingHistory = false }
        let keep = openSessions
        let planSince = account?.assumedFrom
        do {
            base = try await offMainThrowing {
                try store.deleteHistory(before: date, keep: keep)
                return try store.sessions(planSince: planSince)
            }
            newMarks = newMarks.filter { m in base.contains { $0.id == m.key } }
        } catch { return "The sessions could not all be deleted: \(error.localizedDescription)" }
        historyChanged()
        await alertsDidChange()
        return nil
    }

    var keepsConversations = UserDefaults.standard.object(forKey: "keepsConversations") as? Bool ?? true {
        didSet { UserDefaults.standard.set(keepsConversations, forKey: "keepsConversations") }
    }
    private(set) var isSavingConversations = false
    /// When an agent last finished a turn.
    private(set) var lastFinished: Date?
    @ObservationIgnored private var statuses: [String: SessionStatus] = [:]

    // MARK: Other computers

    struct MachineOutcome { let at: Date, problem: String? }
    var machines = AppModel.savedMachines() {
        didSet {
            machinesChanged = true
            guard !AppModel.isTestRun, let d = try? JSONEncoder().encode(machines) else { return }
            UserDefaults.standard.set(String(decoding: d, as: UTF8.self), forKey: "machines")
        }
    }
    private(set) var machineOutcomes: [UUID: MachineOutcome] = [:]
    private(set) var syncing: UUID?
    @ObservationIgnored private var machinesChanged = true
    @ObservationIgnored private var removedMachines: [Machine] = []

    private static func savedMachines() -> [Machine] {
        guard !isTestRun, let s = UserDefaults.standard.string(forKey: "machines") else { return [] }
        return (try? JSONDecoder().decode([Machine].self, from: Data(s.utf8))) ?? []
    }
    func setMachine(_ m: Machine, on: Bool) {
        if let i = machines.firstIndex(where: { $0.id == m.id }) { machines[i].isOn = on }
    }
    /// The copies are deleted between two passes of the indexer, so it never reads a half-removed folder.
    func removeMachine(_ m: Machine) {
        removedMachines.append(m)
        machines.removeAll { $0.id == m.id }
    }
    func machineName(_ s: SessionRow) -> String? {
        s.machine.isEmpty ? nil : machines.first { $0.id.uuidString == s.machine }?.label ?? "Another computer"
    }
    private func syncLoop() async {
        var due: [UUID: Date] = [:]
        while !Task.isCancelled {
            for m in machines where m.isOn && (due[m.id] ?? .distantPast) < .now {
                syncing = m.id
                var problem: String?
                do { try await offMainThrowing { try Machines().sync(m) } } catch { problem = error.localizedDescription }
                syncing = nil
                due[m.id] = .now.addingTimeInterval(180)
                if machines.contains(where: { $0.id == m.id }) { machineOutcomes[m.id] = MachineOutcome(at: .now, problem: problem) }
            }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    // MARK: Prices

    /// Returns what went wrong, if anything.
    func setPrice(_ p: Price?, for name: String) async -> String? {
        guard let store else { return nil }
        let planSince = account?.assumedFrom
        do {
            base = try await offMainThrowing {
                try store.setPrice(p, for: name)
                return try store.sessions(planSince: planSince)
            }
        } catch { return error.localizedDescription }
        historyChanged()
        return nil
    }

    /// Notices sessions that started or finished working since the last look.
    private func noticeChanges() {
        let now = Dictionary(sessions.map { ($0.id, $0.status) }, uniquingKeysWith: { a, _ in a })
        defer { statuses = now }
        guard !statuses.isEmpty else { return }
        for (id, s) in now {
            let before = statuses[id]
            if s == .working, before != .working, before != .needsYou { Sounds.play(.started) }
            if before == .working, s == .idle || s == .standby || s == .ended {
                lastFinished = .now
                Sounds.play(.finished)
            }
        }
    }
    /// True once every agent file has been read to its end.
    @ObservationIgnored private var historyIsCurrent = false
    var alertSettings = AppModel.savedAlertSettings() {
        didSet {
            guard !AppModel.isTestRun, let d = try? JSONEncoder().encode(alertSettings) else { return }
            UserDefaults.standard.set(String(decoding: d, as: UTF8.self), forKey: "alertSettings")
        }
    }
    @ObservationIgnored private var engine = AlertEngine()

    let store: Store?
    private var started = false
    private var base: [SessionRow] = []

    @ObservationIgnored let alerts = Alerts()
    let webhooks = Webhooks()
    @ObservationIgnored private var listener: HookListener?
    @ObservationIgnored private var requests: [String: AttentionRequest] = [:]
    @ObservationIgnored private var turns: [String: TurnReport] = [:]

    // MARK: Needs you

    struct Question { let text: String, since: Date }
    /// What each waiting session asks.
    private(set) var questions: [String: Question] = [:]
    /// Sessions that wait for an answer, longest first.
    var waiting: [SessionRow] {
        sessions.filter { $0.status == .needsYou }.sorted { (questions[$0.id]?.since ?? $0.last) < (questions[$1.id]?.since ?? $1.last) }
    }
    private(set) var hooksOn: Set<AgentClient> = []
    private(set) var agentsPresent: Set<AgentClient> = []
    /// Agents with something on this Mac: their files, their app, a session or a process.
    private(set) var detected: Set<AgentClient> = []
    /// Nothing to show yet, on any page.
    var isEmpty: Bool { sessions.isEmpty && processes.isEmpty }
    private(set) var hooksChecked = false
    private(set) var readsLimits = false
    private(set) var limits: [PlanLimit] = []
    private(set) var budgets: [BudgetState] = []

    func countBudgets() async {
        let all = alertSettings.budgets
        let plan = account?.assumedFrom
        let s = await query { store in try all.map { try store.state($0, planSince: plan) } } ?? []
        if s != budgets { budgets = s }
        let l = await query { try $0.limits() } ?? []
        if l != limits { limits = l }
    }
    func setReadsLimits(_ on: Bool) async -> String? {
        var problem: String?
        do { try await offMainThrowing { try Self.hookSetup.setReadsLimits(on) } } catch { problem = error.localizedDescription }
        await checkHooks()
        return problem
    }
    var canTurnOnHook: Bool { hooksChecked && agentsPresent.contains(.claudeCode) && !hooksOn.contains(.claudeCode) }
    nonisolated private static var hookSetup: HookSetup { HookSetup(home: ProcessInfo.processInfo.environment["AGENTMON_HOME"]) }

    func checkHooks() async {
        let (on, present) = await offMain {
            (Set(HookSetup.clients.filter(Self.hookSetup.isOn)), Set(HookSetup.clients.filter(Self.hookSetup.isPresent)))
        }
        if on != hooksOn { hooksOn = on }
        if present != agentsPresent { agentsPresent = present }
        let found = await offMain { Presence.found(home: ProcessInfo.processInfo.environment["AGENTMON_HOME"]) }.union(
            sessions.map(\.client)
        ).union(processes.map(\.client))
        if found != detected { detected = found }
        let reads = await offMain { Self.hookSetup.readsLimits }
        if reads != readsLimits { readsLimits = reads }
        if !hooksChecked { hooksChecked = true }
    }
    /// For pictures of the app.
    func showExampleBudgets() async {
        guard AppModel.isTestRun else { return }
        var all = Budget()
        var one = Budget()
        (all.amount, one.amount, one.period) = (4000, 150, .week)
        one.client = .claudeCode
        alertSettings.budgets = [all, one]
        _ = await query {
            try $0.save([
                PlanLimit(client: .claudeCode, minutes: 300, used: 62, resets: .now + 2.6 * 3600, at: .now),
                PlanLimit(client: .claudeCode, minutes: 10080, used: 31, resets: .now + 4 * 86400, at: .now),
            ])
        }
        await countBudgets()
    }
    /// For pictures of the app: two invented questions, until the next look at the processes.
    func showExampleQuestion() {
        guard AppModel.isTestRun else { return }
        for (s, text) in zip(live, ["Claude needs your permission to use Bash\nBash: swift test", "Which colour should the chart use?"]) {
            requests[s.id] = AttentionRequest(session: s.id, type: "permission_prompt", message: text, at: .now)
            questions[s.id] = Question(text: text, since: .now.addingTimeInterval(-95))
        }
        for i in sessions.indices where questions[sessions[i].id] != nil { sessions[i].status = .needsYou }
    }
    /// Returns what went wrong, if anything.
    func setHook(_ c: AgentClient, on: Bool) async -> String? {
        var problem: String?
        do { try await offMainThrowing { try Self.hookSetup.set(c, on: on) } } catch { problem = error.localizedDescription }
        await checkHooks()
        return problem
    }

    /// Open sessions, those waiting for an answer first.
    var live: [SessionRow] {
        let open = sessions.filter { $0.status != .ended }
        return open.filter { $0.status == .needsYou } + open.filter { $0.status != .needsYou }
    }

    init() {
        do {
            let custom = ProcessInfo.processInfo.environment["AGENTMON_DB"].map { URL(fileURLWithPath: $0) }
            store = try Store(url: custom ?? Store.defaultURL)
        } catch {
            store = nil
            self.error = "The history database could not be opened: \(error.localizedDescription)"
        }
    }

    /// A run against another database must not notify, listen, or save anything for the real app.
    nonisolated static let isTestRun = ProcessInfo.processInfo.environment["AGENTMON_DB"] != nil

    private static func savedAlertSettings() -> AlertSettings {
        UserDefaults.standard.string(forKey: "alertSettings")
            .flatMap { try? JSONDecoder().decode(AlertSettings.self, from: Data($0.utf8)) } ?? AlertSettings()
    }

    private func fire(_ fired: [FiredAlert]) async {
        guard !fired.isEmpty else { return }
        fired.forEach(alerts.post)
        if !AppModel.isTestRun { webhooks.send(fired, store: store) }
        if fired.contains(where: { $0.kind == .needsYou }) {
            Sounds.play(.needsYou)
        } else if fired.contains(where: { [.failures, .stuck, .loop].contains($0.kind) }) {
            Sounds.play(.failed)
        }
        _ = await query { try $0.record(fired) }
        await alertsDidChange()
    }

    private func alertsDidChange() async {
        unseenAlerts = await query { try $0.unseenAlerts() } ?? 0
        alertsChanged += 1
    }

    /// Marks one alert as seen, or all of them.
    func markSeen(_ a: FiredAlert? = nil) async {
        if let a, a.row == nil { return }
        _ = await query { try $0.markSeen(row: a?.row) }
        await alertsDidChange()
    }

    /// Returns what went wrong, if anything. Saving is turned off first, or the copies would come back.
    func deleteConversations() async -> String? {
        guard let store else { return nil }
        keepsConversations = false
        do { try await offMainThrowing { try store.deleteFullText() } } catch {
            return "The saved copies could not be deleted: \(error.localizedDescription)"
        }
        await unlockConversations(store)
        return nil
    }

    /// Whether the saved copies are encrypted, and if so whether their key is missing.
    private(set) var encryptsConversations = false
    private(set) var conversationsAreLocked = false
    private func unlockConversations(_ store: Store) async {
        encryptsConversations = await offMain { store.conversationsAreEncrypted }
        conversationsAreLocked = false
        guard encryptsConversations, !Self.isTestRun else { return }
        do {
            let open = try await offMainThrowing { try Vault.key().map { try store.unlockConversations($0) } ?? false }
            conversationsAreLocked = !open
        } catch {
            conversationsAreLocked = true
            self.error = error.localizedDescription
        }
    }
    /// Returns what went wrong, if anything. The key stays in the Keychain when this is turned off.
    func setEncryptsConversations(_ on: Bool) async -> String? {
        guard let store, !Self.isTestRun else { return "This is a test run, which leaves the Keychain alone." }
        do { try await offMainThrowing { try store.encryptConversations(on ? Vault.makeKey() : nil) } } catch {
            return error.localizedDescription
        }
        await unlockConversations(store)
        return nil
    }

    func run() async {
        guard !started, let store else { return }
        started = true
        await unlockConversations(store)
        account = await offMain { ClaudeAccount.current() }
        let planSince = account?.assumedFrom
        base = await offMain { (try? store.sessions(planSince: planSince)) ?? [] }
        assignColors(await offMain { (try? store.models()) ?? [] })
        recent = await offMain { (try? store.samples(key: "all", since: .now.addingTimeInterval(-3600))) ?? [] }
        engine = AlertEngine(lastFired: await offMain { (try? store.lastFired()) ?? [:] })
        await alertsDidChange()
        alerts.start()
        listen()
        byClient = await offMain {
            Dictionary(
                uniqueKeysWithValues: AgentClient.allCases.compactMap { c in
                    let past = (try? store.samples(key: "client:\(c.rawValue)", since: .now.addingTimeInterval(-300))) ?? []
                    return past.isEmpty ? nil : (c, past)
                })
        }
        await checkHooks()
        Task { await indexLoop(store) }
        if !AppModel.isTestRun { Task { await syncLoop() } }
        // Not part of the window's own task, which ends when the window closes.
        Task { await sampleLoop(store) }
    }

    private func assignColors(_ uses: [ModelUse]) {
        let slots = ColorSlots.assign(existing: colorSlots, uses: uses, count: Palette.series.count)
        guard slots != colorSlots, !uses.isEmpty else { return }
        colorSlots = slots
        if !AppModel.isTestRun { UserDefaults.standard.set(slots, forKey: "modelColors") }
    }

    private func listen() {
        // A run against a test database leaves the real app's socket alone.
        guard !AppModel.isTestRun else { return }
        do {
            listener = try HookListener { [weak self] event in
                Task { @MainActor in
                    switch event {
                    case .attention(let r): await self?.received(r)
                    case .turn(let t): await self?.received(t)
                    case .limits(let l):
                        _ = await self?.query { try $0.save(l) }
                        await self?.countBudgets()
                    }
                }
            }
        } catch {
            alertError = "Approval alerts are off: \(error.localizedDescription)"
        }
    }

    private func received(_ t: TurnReport) async {
        turns[t.session] = t
        // A turn that began or ended after the question was asked means it was dealt with.
        if let r = requests[t.session], t.at > r.at { await answered(r) }
    }

    private func answered(_ r: AttentionRequest) async {
        guard requests[r.session] == r else { return }
        requests[r.session] = nil
        questions[r.session] = nil
        alerts.clearNeedsYou(r.session)
        _ = await query { try $0.markAnswered(session: r.session) }
        await alertsDidChange()
    }

    private func received(_ r: AttentionRequest) async {
        guard !r.repeats(requests[r.session]) else { return }
        requests[r.session] = r
        questions[r.session] = Question(text: r.message, since: r.at)
        // Shown at once, without waiting for the next look at the processes.
        if let i = sessions.firstIndex(where: { $0.id == r.session }), sessions[i].status != .needsYou {
            sessions[i].status = .needsYou
            asking = sessions.count { $0.status == .needsYou }
        }
        let call = await query { try $0.unansweredCall(session: r.session) } ?? nil
        let title = sessions.first { $0.id == r.session }?.title ?? "Claude Code"
        let body = [r.message, call ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
        if requests[r.session] == r { questions[r.session] = Question(text: body, since: r.at) }
        guard alertSettings.enabled.contains(.needsYou) else { return }
        await fire([FiredAlert(ts: r.at, kind: .needsYou, key: r.session, session: r.session, title: title, body: body)])
    }

    private func indexLoop(_ store: Store) async {
        let indexer = Indexer(store: store)
        var listIsBehind = false
        var listRead = Date.distantPast
        var listTook = 0.0
        while !Task.isCancelled {
            do {
                if machinesChanged {
                    machinesChanged = false
                    let all = machines
                    let gone = removedMachines
                    try await offMainThrowing {
                        indexer.include(all, in: Machines())
                        for m in gone { try store.remove(m, from: Machines()) }
                    }
                    removedMachines.removeAll { gone.contains($0) }
                    if !gone.isEmpty {
                        base = await offMain { (try? store.sessions()) ?? [] }
                        historyChanged()
                    }
                }
                // Some agents' long text is saved while it is read.
                store.setSavesFullText(keepsConversations)
                let p = try await offMainThrowing { try indexer.update(budget: 256 << 20) }
                if progress != p { progress = p }
                let problem = p.failures.first.map { "Could not read \(($0.key as NSString).lastPathComponent): \($0.value)" }
                if error != problem { error = problem }
                if p.changed { listIsBehind = true }
                // With years of history this takes a while, so the rest between is twenty times as long.
                if listIsBehind, listRead.addingTimeInterval(listTook * 20) < .now {
                    let planSince = account?.assumedFrom
                    let began = Date()
                    base = try await offMainThrowing { try store.sessions(planSince: planSince) }
                    assignColors(try await offMainThrowing { try store.models() })
                    (listIsBehind, listRead, listTook) = (false, .now, Date().timeIntervalSince(began))
                    historyChanged()
                }
                if p.bytesLeft > 0 { continue }
                historyIsCurrent = true
                if keepsConversations {
                    // In small steps, so new activity is still picked up while old text is saved.
                    let looked = try await offMainThrowing { try store.saveFullText() }
                    isSavingConversations = looked == 400
                    if isSavingConversations { continue }
                } else {
                    isSavingConversations = false
                }
            } catch {
                self.error = "Reading agent history failed: \(error.localizedDescription)"
            }
            await pause()
        }
    }

    /// What the loop below keeps from one round to the next.
    private struct Rounds {
        private var last: [String: Date] = [:]
        var counted = -1
        var countedDay = Date.distantPast
        var week: WeekSummary?
        var failures: [String: Int] = [:]
        var loops: [String: LoopSign] = [:]

        /// True once every `seconds`, however long the pauses are.
        mutating func due(_ what: String, _ seconds: Double) -> Bool {
            let now = Date()
            if let d = last[what], now.timeIntervalSince(d) < seconds - 0.5, now >= d { return false }
            last[what] = now
            return true
        }
    }

    /// Today's totals, which are only counted when they can have changed.
    private struct Counts: Sendable {
        var totals: Store.Totals?
        var billing: BillingSplit?
        var failures: [String: Int]?
        var loops: [String: LoopSign]?

        init(_ store: Store, today: Date, now: Date, account: ClaudeAccount?) {
            let recently = now.addingTimeInterval(-AlertSettings.failureWindow)
            totals = try? store.totals(since: today)
            billing = try? store.billing(since: today, planSince: account?.assumedFrom)
            failures = try? store.failures(since: recently)
            loops = try? store.loops(since: recently)
        }
    }

    /// One look at the open sessions and what they use.
    private struct Look: Sendable {
        var sessions: [SessionRow]
        var processes: [AgentProcess]
        /// Questions whose session has gone on since.
        var answered: [AttentionRequest]
        var learnedBilling: Bool
        var counts: Counts?
    }

    private func sampleLoop(_ store: Store) async {
        let sampler = ProcessSampler()
        let watcher = BillingWatcher()
        // AGENTMON_DEMO=<file> shows invented processes instead of this Mac's.
        let demo = AppModel.isTestRun ? ProcessInfo.processInfo.environment["AGENTMON_DEMO"] : nil
        if demo == nil { _ = await offMain { sampler.sample() } }
        var rounds = Rounds()
        while !Task.isCancelled {
            await pause()
            if viewsAreBehind, isWatched {
                viewsAreBehind = false
                revision += 1
            }
            let base = self.base
            let requests = self.requests
            let turns = self.turns
            let record = rounds.due("record", 10)
            let prune = rounds.due("prune", 3600)
            // Today's totals only change with the history, the day, or slowly with time.
            let changes = self.changes
            let today = Calendar.current.startOfDay(for: .now)
            let slowly = rounds.due("totals", 30)
            let count = slowly || changes != rounds.counted || today != rounds.countedDay
            (rounds.counted, rounds.countedDay) = (changes, today)
            if rounds.due("account", 60) { account = await offMain { ClaudeAccount.current() } }
            let account = self.account
            let look = await offMain {
                let answered = requests.values.filter { (try? store.hasProgress(session: $0.session, since: $0.at)) == true }
                let waiting = Set(requests.keys).subtracting(answered.map(\.session))
                let (sessions, processes) = Live.join(
                    sessions: base, processes: demo.map { Demo.processes($0) } ?? sampler.sample(), waiting: waiting, turns: turns)
                let now = Date()
                if record { try? store.record(ts: now, values: Self.resourceUse(sessions, processes)) }
                if prune { try? store.pruneSamples(olderThan: now.addingTimeInterval(-14 * 86400)) }
                let learned = record && watcher.observe(sessions: sessions, processes: processes, account: account, store: store)
                return Look(
                    sessions: sessions, processes: processes, answered: answered, learnedBilling: learned,
                    counts: count ? Counts(store, today: today, now: now, account: account) : nil)
            }
            await show(look, rounds: &rounds)
            if look.learnedBilling {
                self.base = await offMain { (try? store.sessions(planSince: account?.assumedFrom)) ?? base }
                historyChanged()
            }
            await checkAlerts(rounds: &rounds)
            if rounds.due("health", 60) { await checkHealth() }
            keepReading(record: record)
        }
    }

    /// CPU, memory and power of everything together, each open session and each agent.
    private nonisolated static func resourceUse(
        _ sessions: [SessionRow], _ processes: [AgentProcess]
    ) -> [String: (cpu: Double, memory: Double, watts: Double)] {
        func sum(_ ps: [AgentProcess]) -> (cpu: Double, memory: Double, watts: Double) {
            ps.reduce((0, 0, 0)) { ($0.0 + $1.cpu, $0.1 + Double($1.memory), $0.2 + $1.watts) }
        }
        var values = ["all": sum(processes)]
        for s in sessions where s.pid != nil { values[s.id] = (s.cpu, Double(s.memory), s.watts) }
        for (c, ps) in Dictionary(grouping: processes, by: \.client) { values["client:\(c.rawValue)"] = sum(ps) }
        return values
    }

    /// The newest version of each agent that this Mac knows of.
    private(set) var newestVersions: [AgentClient: String] = [:]
    private(set) var installedVersions: [AgentClient: String] = [:]
    func newerVersion(than s: SessionRow) -> String? {
        guard !s.version.isEmpty, let newest = newestVersions[s.client], AgentVersions.isNewer(newest, than: s.version) else { return nil }
        return newest
    }

    /// Only what differs is set, as every change draws views again.
    private func show(_ look: Look, rounds: inout Rounds) async {
        let joined = withNewMarks(look.sessions)
        if sessions != joined {
            sessions = joined
            noticeChanges()
            let w = sessions.filter { $0.status == .working }.count
            let a = sessions.filter { $0.status == .needsYou }.count
            if w != working { working = w }
            if a != asking { asking = a }
            compareVersions()
        }
        for r in look.answered { await answered(r) }
        if processes != look.processes { processes = look.processes }
        if let counts = look.counts {
            if let t = counts.totals, t != today { today = t }
            if let b = counts.billing, b != todayBilling { todayBilling = b }
            if let f = counts.failures { rounds.failures = f }
            if let l = counts.loops { rounds.loops = l }
            await countBudgets()
        }
        writeGlance()
    }

    private func checkAlerts(rounds: inout Rounds) async {
        var risks: [RiskRow] = []
        if alertSettings.enabled.contains(.risky) {
            risks = await query { try $0.risks(since: .now.addingTimeInterval(-AlertSettings.failureWindow)) } ?? []
        }
        // From nine in the morning of the week's first day.
        if alertSettings.enabled.contains(.weekly), historyIsCurrent, Calendar.current.component(.hour, from: .now) >= 9,
            rounds.due("week", 900)
        {
            rounds.week = await query { try $0.lastWeek() } ?? nil
        }
        if rounds.due("update", 3600) {
            Task {
                await lookForUpdateDaily()
                await lookForAgentVersionsDaily()
            }
        }
        let readings = AlertEngine.readings(
            sessions: sessions, processes: processes, costToday: todayBilling, settings: alertSettings,
            failures: rounds.failures, loops: rounds.loops, budgets: budgets, limits: limits, risks: risks, week: rounds.week,
            historyIsCurrent: historyIsCurrent)
        await fire(engine.evaluate(readings, settings: alertSettings))
    }

    private func compareVersions() {
        let known = installedVersions.merging(onlineVersions) { AgentVersions.isNewer($1, than: $0) ? $1 : $0 }
        let newest = AgentVersions.newest(sessions: sessions, installed: known)
        if newest != newestVersions { newestVersions = newest }
    }

    private func checkHealth() async {
        await checkHooks()
        if !Self.isTestRun {
            let installed = await offMain { AgentVersions.installed() }
            if installed != installedVersions { installedVersions = installed }
            compareVersions()
        }
        let f = await query { try $0.healthFacts(since: .now.addingTimeInterval(-7 * 86400)) } ?? Health.Facts()
        let checks = Health.checks(f, open: live, unseen: unseenAlerts)
        if checks != health { health = checks }
        let since = Self.formatsSince
        let m = await query { try $0.formatNotices(since: since) } ?? []
        if m != missing { missing = m }
    }

    /// Keeps the last hour of readings, and the last five minutes of each agent.
    private func keepReading(record: Bool) {
        func reading(_ ts: Date, _ ps: [AgentProcess]) -> ResourceSample {
            ResourceSample(
                ts: ts, cpu: ps.reduce(0) { $0 + $1.cpu }, memory: ps.reduce(0) { $0 + Double($1.memory) },
                watts: ps.reduce(0) { $0 + $1.watts })
        }
        now = reading(.now, processes)
        guard record else { return }
        let cutoff = Date.now.addingTimeInterval(-3600)
        recent.append(now)
        recent.removeAll { $0.ts < cutoff }
        let groups = Dictionary(grouping: processes, by: \.client)
        for c in AgentClient.allCases {
            // An agent that is not running has no reading, which is different from zero.
            if let ps = groups[c] {
                byClient[c, default: []].append(reading(now.ts, ps))
                byClient[c]?.removeAll { $0.ts < now.ts.addingTimeInterval(-300) }
            } else {
                byClient[c] = nil
            }
        }
    }

    /// Tells the widget and Shortcuts, when something changed and at least once a minute.
    @ObservationIgnored private var glanceCost = ""
    @ObservationIgnored private var glanceReloaded = Date.distantPast
    private func writeGlance() {
        guard !Self.isTestRun else { return }
        let g = currentGlance
        // Reloading a widget too often makes macOS put it off, so a new cost alone waits.
        let changed = !g.isSame(as: glance) || (g.shownCost != glanceCost && g.at.timeIntervalSince(glanceReloaded) > 300)
        guard changed || g.at.timeIntervalSince(glance.at) > 60 else { return }
        // The widget says the app isn't running when this is old, as after sleep.
        let reloads = changed || !glance.isCurrent(g.at)
        glance = g
        do { try g.write() } catch { return }
        if reloads {
            (glanceCost, glanceReloaded) = (g.shownCost, g.at)
            WidgetCenter.shared.reloadAllTimelines()
        }
    }
    /// On quitting, so the widget doesn't go on showing sessions.
    func endGlance() {
        guard !Self.isTestRun else { return }
        glance.at = .distantPast
        try? glance.write()
        WidgetCenter.shared.reloadAllTimelines()
    }
    struct Unstopped { let name: String, processes: [AgentProcess] }
    var unstopped: Unstopped?
    func checkStopped(_ name: String, _ group: [AgentProcess]) {
        Task {
            try? await Task.sleep(for: .seconds(5))
            let left = await offMain { group.filter(ProcessStop.isRunning) }
            if !left.isEmpty { unstopped = Unstopped(name: name, processes: left) }
        }
    }
    var currentGlance: Glance {
        var g = Glance()
        let waits = sessions.filter { $0.status == .needsYou || $0.status == .idle }.sorted {
            ($0.status == .needsYou ? 0 : 1, $1.last) < ($1.status == .needsYou ? 0 : 1, $0.last)
        }
        (g.at, g.working, g.costToday, g.chargesToday, g.tokensToday) = (
            .now, working, today.cost, todayBilling.total - todayBilling.subscription, today.tokens
        )
        g.waiting = waits.prefix(50).map {
            Glance.Item(title: String($0.title.prefix(200)), project: $0.project, agent: $0.client.name, asks: $0.status == .needsYou)
        }
        return g
    }

    /// Runs a store query off the main thread; nil on failure.
    func query<T: Sendable>(_ work: @escaping @Sendable (Store) throws -> T) async -> T? {
        guard let store else { return nil }
        return await offMain { try? work(store) }
    }
}

func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await Task.detached(priority: .utility, operation: work).value
}
func offMainThrowing<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await Task.detached(priority: .utility, operation: work).value
}
