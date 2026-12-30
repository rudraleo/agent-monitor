import CryptoKit
import Foundation
import Security

/// The key that saved conversations are encrypted with, kept in this Mac's login Keychain.
public enum Vault {
    private static let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Agent Monitor",
        kSecAttrAccount as String: "Saved conversations",
    ]

    /// Nil when there is none. Throws if the Keychain is locked or access was refused.
    public static func key() throws -> SymmetricKey? {
        var q = item
        var found: CFTypeRef?
        q[kSecReturnData as String] = true
        switch SecItemCopyMatching(q as CFDictionary, &found) {
        case errSecSuccess: return (found as? Data).map { SymmetricKey(data: $0) }
        case errSecItemNotFound: return nil
        case let s: throw problem(s)
        }
    }

    /// Makes a key and reads it back, so nothing is encrypted with a key that was not kept.
    public static func makeKey() throws -> SymmetricKey {
        if let k = try key() { return k }
        let new = SymmetricKey(size: .bits256)
        var q = item
        q[kSecValueData as String] = new.withUnsafeBytes { Data($0) }
        let s = SecItemAdd(q as CFDictionary, nil)
        guard s == errSecSuccess else { throw problem(s) }
        guard let kept = try key(), kept == new else { throw ToolError("The key could not be read back from the Keychain.") }
        return kept
    }

    private static func problem(_ s: OSStatus) -> ToolError {
        ToolError("The Keychain could not be used: \((SecCopyErrorMessageString(s, nil) as String?) ?? "error \(s)")")
    }
}
