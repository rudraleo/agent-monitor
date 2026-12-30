import Foundation

/// Which code a copy of the app was made from, as `Scripts/stamp.sh` records it.
public struct BuildInfo: Sendable, Equatable {
    public let version: String
    /// Short, with a "+" if files were changed since. Empty if it was not recorded.
    public let commit: String
    /// Nil for a release. Empty for a commit that was on no branch.
    public let branch: String?
    public let built: Date?

    public static let current = BuildInfo(Bundle.main.infoDictionary)

    public init(_ info: [String: Any]?) {
        version = info?["CFBundleShortVersionString"] as? String ?? "Unknown"
        commit = info?["AMCommit"] as? String ?? ""
        branch = info?["AMBranch"] as? String
        built = (info?["AMBuilt"] as? Int).map { Date(timeIntervalSince1970: Double($0)) }
    }

    public var isDevelopment: Bool { branch != nil }

    /// For reports that are passed on, so without the branch, whose name can say what someone works on.
    public var label: String {
        commit.isEmpty ? version : "\(version) (\(isDevelopment ? "development build, " : "")\(commit))"
    }

    /// The lines under the version in the About window and in Settings.
    public var details: [String] {
        var lines: [String] = []
        if isDevelopment { lines.append("Development build") }
        let code = [branch ?? "", commit].filter { !$0.isEmpty }.joined(separator: " · ")
        if !code.isEmpty { lines.append(isDevelopment ? code : "Commit \(code)") }
        if let built { lines.append("Built \(built.formatted(date: .abbreviated, time: .shortened))") }
        return lines
    }
}
