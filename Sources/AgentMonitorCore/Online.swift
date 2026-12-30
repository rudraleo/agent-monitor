import Foundation

/// The few questions the app asks a server, each only after someone turned it on or pressed its button.
enum Online {
    /// Says which program asks and nothing else: no version, no identifier, no cookies.
    static func get(_ url: URL, from name: String, accept: String = "application/json") async throws -> Data {
        var r = URLRequest(url: url, timeoutInterval: 15)
        r.setValue(accept, forHTTPHeaderField: "Accept")
        r.setValue("AgentMonitor", forHTTPHeaderField: "User-Agent")
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        let session = URLSession(configuration: c)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: r)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw ToolError(
                code == 403 || code == 429
                    ? "\(name) is limiting how often it can be asked. Try again in an hour." : "\(name) could not say (error \(code)).")
        }
        return data
    }
}
