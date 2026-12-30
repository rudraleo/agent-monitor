import AgentMonitorCore
import SwiftUI

/// What is set up for each agent, and the changes asked for on the Extensions page.
@MainActor @Observable final class ExtensionsModel {
    enum Selection: Hashable {
        case agent(AgentClient)
        case marketplace(String)
    }
    struct Notice: Equatable {
        let text: String
        let isError: Bool
    }

    /// The agents found on this Mac.
    var clients: [AgentClient] = []

    var selection: Selection = .agent(.claudeCode)
    private(set) var items: [AgentClient: [AgentExtension]] = [:]
    private(set) var catalogs: [String: Catalog] = [:]
    private(set) var problems: [String: String] = [:]
    private(set) var contents: [CatalogPlugin: Result<PluginContents, ToolError>] = [:]
    /// What is running now. Changes are made one at a time.
    private(set) var busy: String?
    var notice: Notice?
    private(set) var preferences: [ClaudePreference] = []

    private var configured: [Marketplace] = []
    /// Marketplaces added here that no agent knows about yet.
    private var saved: [Marketplace] = []

    @ObservationIgnored private let home = ProcessInfo.processInfo.environment["AGENTMON_HOME"]
    @ObservationIgnored let tools: AgentTools
    @ObservationIgnored private let markets: Marketplaces
    @ObservationIgnored private let inventory: ExtensionInventory

    init() {
        tools = AgentTools(home: home)
        markets = Marketplaces(home: home)
        inventory = ExtensionInventory(home: home)
        if !AppModel.isTestRun, let d = UserDefaults.standard.data(forKey: "marketplaces") {
            saved = (try? JSONDecoder().decode([Marketplace].self, from: d)) ?? []
        }
    }

    var marketplaces: [Marketplace] {
        let known = Set(configured.map(\.id))
        let own = configured + saved.filter { !known.contains($0.id) }
        let directory = tools.path(.claude) == nil ? [] : [Marketplace(url: Marketplace.directory, name: "Anthropic directory")]
        return directory + own.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    func load() async {
        let inventory = inventory
        let markets = markets
        let found = await offMain { Presence.found(home: ProcessInfo.processInfo.environment["AGENTMON_HOME"]) }
        let present = ExtensionInventory.clients.filter(found.contains)
        if clients != present { clients = present }
        if case .agent(let c) = selection, !present.contains(c), let first = present.first { selection = .agent(first) }
        async let lists = withTaskGroup(of: (AgentClient, [AgentExtension]).self) { g in
            for c in present { g.addTask { (c, await offMain { inventory.load(c) }) } }
            return await g.reduce(into: [AgentClient: [AgentExtension]]()) { $0[$1.0] = $1.1 }
        }
        async let places = offMain { markets.configured() }
        let tools = tools
        async let prefs = offMain { tools.claudePreferences() }
        (items, configured, preferences) = await (lists, places, prefs)
    }

    func loadCatalog(_ m: Marketplace, refresh: Bool = false) async {
        guard refresh || catalogs[m.id] == nil else { return }
        problems[m.id] = nil
        do { catalogs[m.id] = try await read(m, refresh: refresh) } catch { problems[m.id] = error.localizedDescription }
    }
    private func read(_ m: Marketplace, refresh: Bool) async throws -> Catalog {
        let markets = markets
        return try await offMainThrowing { try markets.catalog(m, refresh: refresh) }
    }

    func loadContents(_ p: CatalogPlugin) async {
        if case .success = contents[p] { return }
        let markets = markets
        do { contents[p] = .success(try await offMainThrowing { try markets.contents(p) }) } catch {
            contents[p] = .failure(error as? ToolError ?? ToolError(error.localizedDescription))
        }
    }

    /// Looks inside first, and keeps the address only if it is a marketplace. Installs nothing.
    func addMarketplace(_ typed: String) async throws {
        let url = try Marketplace.address(typed)
        if let known = marketplaces.first(where: { $0.id == url.lowercased() }) {
            selection = .marketplace(known.id)
            return
        }
        let c = try await read(Marketplace(url: url, name: ""), refresh: false)
        let m = Marketplace(url: url, name: c.name.isEmpty ? url : c.name)
        catalogs[m.id] = c
        save(saved + [m])
        selection = .marketplace(m.id)
    }

    func forget(_ m: Marketplace) {
        save(saved.filter { $0.id != m.id })
        selection = .agent(clients.first ?? .claudeCode)
    }
    private func save(_ list: [Marketplace]) {
        saved = list
        if !AppModel.isTestRun, let d = try? JSONEncoder().encode(list) { UserDefaults.standard.set(d, forKey: "marketplaces") }
    }

    // MARK: Changes

    /// Runs one change, then reads the setup again so the page shows what really happened.
    @discardableResult
    func change(_ doing: String, done: String, _ work: @escaping @Sendable () throws -> Void) async -> Bool {
        guard busy == nil else { return false }
        busy = doing
        notice = nil
        var ok = true
        do {
            try await offMainThrowing(work)
            notice = Notice(text: done, isError: false)
        } catch {
            ok = false
            notice = Notice(text: error.localizedDescription, isError: true)
        }
        await load()
        busy = nil
        return ok
    }

    func setEnabled(_ e: AgentExtension, _ on: Bool) async {
        let tools = tools
        await change("Turning \(e.name) \(on ? "on" : "off")", done: "\(e.name) is \(on ? "on" : "off") for new \(e.client.name) sessions.")
        { try tools.setEnabled(e, on) }
    }
    func set(_ p: ClaudePreference, to v: ClaudePreference.Value?) async {
        let tools = tools
        await change("Saving \(p.title)", done: "\(p.title) was saved. New Claude Code sessions will use it.") { try tools.set(p, to: v) }
    }
    func remove(_ e: AgentExtension) async {
        let tools = tools
        await change("Removing \(e.name)", done: "\(e.name) was removed from \(e.client.name).") { try tools.remove(e) }
    }
    func update(_ e: AgentExtension) async {
        let tools = tools
        await change("Updating \(e.name)", done: "\(e.name) is up to date.") { _ = try tools.update(e) }
    }
    func copy(_ e: AgentExtension, to c: AgentClient) async {
        let tools = tools
        await change("Copying \(e.name)", done: "\(e.name) was copied to \(c.name).") { try tools.copy(e, to: c) }
    }
    func removeMarketplace(_ m: Marketplace, from c: AgentClient) async {
        let markets = markets
        // Still listed here afterwards, so it can be put back.
        if !saved.contains(where: { $0.id == m.id }) { save(saved + [Marketplace(url: m.url, name: m.name)]) }
        await change("Removing \(m.name)", done: "\(m.name) was removed from \(c.name).") { try markets.remove(m, from: c) }
    }

    /// Carries on after a failure, and says which agents it worked for.
    func each(_ clients: [AgentClient], _ doing: String, _ did: String, _ work: @escaping @Sendable (AgentClient) throws -> Void) async
        -> Bool
    {
        await change(doing, done: "\(did) \(clients.map(\.name).formatted()). New sessions will use it.") {
            var worked: [String] = []
            var failed: [String] = []
            for c in clients {
                do {
                    try work(c)
                    worked.append(c.name)
                } catch { failed.append("\(c.name): \(error.localizedDescription)") }
            }
            if !failed.isEmpty {
                throw ToolError(
                    (worked.isEmpty ? "" : "\(did) \(worked.formatted()). ") + "It didn't work for " + failed.joined(separator: "\n"))
            }
        }
    }
    func install(_ p: CatalogPlugin, from m: Marketplace, to clients: [AgentClient]) async -> Bool {
        let markets = markets
        return await each(clients, "Installing \(p.name)", "\(p.name) was installed for") { try markets.install(p, from: m, to: $0) }
    }
    func add(_ s: MCPServer, to clients: [AgentClient]) async -> Bool {
        let tools = tools
        return await each(clients, "Adding \(s.name)", "\(s.name) was added to") { try tools.add(s, to: $0) }
    }

    func isInstalled(_ p: CatalogPlugin, from m: Marketplace, in c: AgentClient) -> Bool {
        (items[c] ?? []).contains { e in
            guard e.kind == .plugin || e.kind == .mod else { return false }
            // Only Claude Code tells apart plugins with the same name.
            return c == .claudeCode ? e.key == "\(p.name)@\(m.isDirectory ? m.url : m.names[c] ?? "")" : e.key == p.name
        }
    }
}
