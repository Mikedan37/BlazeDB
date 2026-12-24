// The password sample in Docs/GettingStarted/README.md, word for word.
#if canImport(Security)
import Foundation
import Security

enum DatabasePassword {
    struct KeychainError: Error { let status: OSStatus }

    /// Returns the password stored in the Keychain. The first time, it creates a random one and stores it.
    static func loadOrCreate(account: String = "blazedb") throws -> String {
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Bundle.main.bundleIdentifier ?? "BlazeDB",
            kSecAttrAccount as String: account,
        ]

        var search = item
        search[kSecReturnData as String] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &found)
        if status == errSecSuccess, let data = found as? Data, let password = String(data: data, encoding: .utf8) {
            return password
        }
        // After any other error, such as a locked device, stop here. A new password could not open the existing file.
        guard status == errSecItemNotFound else { throw KeychainError(status: status) }

        let password = makePassword()
        var new = item
        new[kSecValueData as String] = Data(password.utf8)
        new[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let added = SecItemAdd(new as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainError(status: added) }
        return password
    }

    /// Two random UUIDs, and an ending with every kind of character BlazeDB asks for.
    static func makePassword() -> String {
        UUID().uuidString + UUID().uuidString + "aA1!"
    }
}
#endif
