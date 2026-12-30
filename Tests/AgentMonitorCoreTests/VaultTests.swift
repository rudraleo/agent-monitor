import CryptoKit
import Foundation
import Testing

@testable import AgentMonitorCore

@Suite struct VaultTests {
    private let long = String(repeating: "filler words ", count: 200) + "a marmalade sandwich"

    @Test func encryptedCopiesNeedTheirKey() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("c.sqlite")
        let key = SymmetricKey(size: .bits256)
        do {
            let a = try Archive(url: url)
            try a.save([.init(event: 1, ts: 1, input: long, output: nil), .init(event: 2, ts: 2, input: "x", output: "Crème brûlée")])
            #expect(a.find("marmalade sand").map(\.event) == [1])
            try a.encrypt(key)
            #expect(a.isEncrypted && !a.isLocked)
            #expect(a.body(event: 1, ts: 1)?.input == long && a.body(event: 2, ts: 2)?.output == "Crème brûlée")
            #expect(a.find("Marmalade sand").map(\.event) == [1] && a.find("creme").map(\.event) == [2] && a.find("absent").isEmpty)
            try a.save([.init(event: 3, ts: 3, input: "marmalade again", output: nil)])
            #expect(a.find("marmalade").map(\.event) == [3, 1])
            #expect(try a.indexMissing(limit: 10) == 0)
        }
        // Neither the text nor its words are left in the file.
        let raw = try Data(contentsOf: url)
        #expect(
            raw.range(of: Data("marmalade".utf8)) == nil && raw.range(of: Data("filler".utf8)) == nil
                && raw.range(of: Data("bvx".utf8)) == nil)

        let b = try Archive(url: url)
        #expect(b.isLocked && b.body(event: 1, ts: 1)?.input == nil && b.find("marmalade").isEmpty)
        #expect(throws: ToolError.self) { try b.save([.init(event: 4, ts: 4, input: "plain", output: nil)]) }
        #expect(throws: ToolError.self) { try b.encrypt(nil) }
        #expect(try !b.unlock(SymmetricKey(size: .bits256)))
        #expect(b.isLocked)
        #expect(try b.unlock(key))
        // Plain again, and quick to search again.
        try b.encrypt(nil)
        #expect(!b.isEncrypted && b.body(event: 1, ts: 1)?.input == long && b.find("marmalade").map(\.event) == [3, 1])
    }

    @Test func aLostKeyCanBeLeftBehind() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("c.sqlite")
        do {
            let a = try Archive(url: url)
            try a.save([.init(event: 1, ts: 1, input: long, output: nil)])
            try a.encrypt(SymmetricKey(size: .bits256))
        }
        let b = try Archive(url: url)
        try b.removeAll()
        #expect(!b.isEncrypted)
        try b.save([.init(event: 1, ts: 1, input: "new", output: nil)])
        #expect(b.body(event: 1, ts: 1)?.input == "new")
    }

    @Test func oneUnreadableCopyChangesNothing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = try Archive(url: dir.appendingPathComponent("c.sqlite"))
        try a.save([.init(event: 1, ts: 1, input: long, output: nil), .init(event: 2, ts: 2, input: long, output: nil)])
        try a.spoil(event: 2)
        #expect(throws: ToolError.self) { try a.encrypt(SymmetricKey(size: .bits256)) }
        #expect(!a.isEncrypted && a.body(event: 1, ts: 1)?.input == long && a.find("marmalade").map(\.event) == [2, 1])
    }
}
