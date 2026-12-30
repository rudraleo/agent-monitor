import Foundation

/// The source folder this copy of the app was built from, and whether it has moved on since.
public struct SourceBuild: Sendable {
    public let folder: String
    public let built: Date

    public init(folder: String, built: Date) { (self.folder, self.built) = (folder, built) }

    /// `Scripts/bundle.sh` records both values in the app.
    public init?(_ info: [String: Any]?) {
        guard let info, let f = info["AMSourceFolder"] as? String, let t = info["AMBuilt"] as? Int,
            FileManager.default.isReadableFile(atPath: f + "/Scripts/bundle.sh")
        else { return nil }
        self.init(folder: f, built: Date(timeIntervalSince1970: Double(t)))
    }

    /// The newest change to anything that goes into the app.
    public func newestChange() -> Date? {
        var newest: Date?
        func look(_ path: String) {
            guard let d = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { return }
            newest = max(newest ?? d, d)
        }
        look(folder + "/Package.swift")
        look(folder + "/Package.resolved")
        for top in ["Sources", "Resources", "Scripts"] {
            guard let files = FileManager.default.enumerator(atPath: "\(folder)/\(top)") else { continue }
            for case let f as String in files where !(f as NSString).lastPathComponent.hasPrefix(".") {
                look("\(folder)/\(top)/\(f)")
            }
        }
        return newest
    }
    public var hasChanged: Bool { newestChange().map { $0 > built } ?? false }

    /// Builds the app again and returns the new copy. The old one stays if the build fails.
    public func rebuild() throws -> URL {
        let r = try Program.run("/bin/bash", [folder + "/Scripts/bundle.sh"], home: NSHomeDirectory(), timeout: 900)
        guard r.status == 0 else {
            let said = String(decoding: r.out + r.err, as: UTF8.self).split(separator: "\n")
            let why = said.filter { $0.contains("error:") }.prefix(3).joined(separator: "\n")
            throw ToolError(why.isEmpty ? said.suffix(3).joined(separator: "\n") : why)
        }
        return URL(fileURLWithPath: folder + "/build/Agent Monitor.app")
    }

    /// Waits for process `pid` to end, puts `new` where the running app is, and opens it.
    /// Values are passed as arguments, never as part of the script.
    public static func reopen(_ new: URL, at running: URL, after pid: Int32, open: String = "/usr/bin/open") throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [
            "-c",
            """
            i=0; while kill -0 "$1" 2>/dev/null; do i=$((i+1)); [ $i -gt 150 ] && exit 1; sleep 0.2; done
            if [ "$2" != "$3" ]; then
              rm -rf "$3.new" && ditto "$2" "$3.new" && rm -rf "$3" && mv "$3.new" "$3" || exit 1
            fi
            "$4" "$3"
            """, "sh", String(pid), new.standardizedFileURL.path, running.standardizedFileURL.path, open,
        ]
        try p.run()
    }
}
