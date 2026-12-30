import AgentMonitorGlance
import AppIntents
import Foundation

// Scripts/intents.sh compiles this file on its own to tell Shortcuts what is in it,
// so it uses nothing else from the app.

private struct NotReady: LocalizedError { var errorDescription: String? { "Agent Monitor is still starting. Try again in a moment." } }

/// Shortcuts starts the app if needed, which then takes a moment to look around.
private func current() async throws -> Glance {
    for _ in 0..<40 {
        if let g = Glance.read(), g.isCurrent() { return g }
        try await Task.sleep(for: .milliseconds(250))
    }
    throw NotReady()
}

struct WaitingAgents: AppIntent {
    static let title: LocalizedStringResource = "Get Agents Waiting for Me"
    static let description = IntentDescription(
        "Gives the titles of sessions that need a permission or an answer, or have finished their turn.")
    @Parameter(title: "Only Those That Ask Something", default: false) var onlyAsking: Bool
    func perform() async throws -> some IntentResult & ReturnsValue<[String]> {
        let g = try await current()
        return .result(value: g.waiting.filter { $0.asks || !onlyAsking }.map { "\($0.title) (\($0.project), \($0.agent))" })
    }
}

struct WorkingAgents: AppIntent {
    static let title: LocalizedStringResource = "Count Working Agents"
    static let description = IntentDescription("Gives the number of sessions that are working right now.")
    func perform() async throws -> some IntentResult & ReturnsValue<Int> { .result(value: try await current().working) }
}

struct CostToday: AppIntent {
    static let title: LocalizedStringResource = "Get Agent Cost Today"
    static let description = IntentDescription("Gives today's cost in US dollars, estimated at list prices.")
    @Parameter(title: "Only What Is Charged by Use", description: "Leaves out usage that a plan covers.", default: false) var onlyCharges:
        Bool
    func perform() async throws -> some IntentResult & ReturnsValue<Double> {
        let g = try await current()
        return .result(value: onlyCharges ? g.chargesToday : g.costToday)
    }
}
