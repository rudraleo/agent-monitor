import Foundation

/// A version published on GitHub. Asked for only when someone presses the button, or turned on looking once a day.
public struct Release: Sendable, Equatable, Codable {
    public var version: String
    public var page: URL

    static let latest = URL(string: "https://api.github.com/repos/rudraleo/agent-monitor/releases/latest")!
    private static let pages = "https://github.com/rudraleo/agent-monitor/releases/"

    init?(json: Data) {
        guard let o = (try? JSONSerialization.jsonObject(with: json)) as? JSON else { return nil }
        let tag = o.str("tag_name")
        let v = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        // Only this project's own page is ever opened.
        guard v.isWhole(#"\d+(\.\d+){1,3}"#), o.str("html_url").hasPrefix(Self.pages), let page = URL(string: o.str("html_url")) else {
            return nil
        }
        (version, self.page) = (v, page)
    }

    public func isNewer(than other: String) -> Bool {
        func parts(_ s: String) -> [Int] { s.split(separator: ".").map { Int($0) ?? 0 } }
        let (a, b) = (parts(version), parts(other))
        for i in 0..<max(a.count, b.count) {
            let (x, y) = (i < a.count ? a[i] : 0, i < b.count ? b[i] : 0)
            if x != y { return x > y }
        }
        return false
    }

    public static func fetch() async throws -> Release {
        var r = URLRequest(url: latest, timeoutInterval: 15)
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // Says which program asks and nothing else: no version, no identifier.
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
                    ? "GitHub is limiting how often it can be asked. Try again in an hour." : "GitHub could not say (error \(code)).")
        }
        guard let release = Release(json: data) else { throw ToolError("GitHub's answer could not be understood.") }
        return release
    }
}
