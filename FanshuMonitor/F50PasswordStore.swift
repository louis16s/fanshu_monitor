import Foundation
import LocalAuthentication
import Security

nonisolated protocol F50PasswordStore: Sendable {
    func load(for network: String) async throws -> String?
    func save(_ password: String, for network: String) async throws
    func remove(for network: String) async throws
}

// Use the local login keychain. This build does not require a provisioned
// keychain access group. Keep all synchronous Security calls off MainActor.
actor F50Keychain: F50PasswordStore {
    private enum Failure: Error { case keychain(OSStatus), invalidData }

    private func query(_ network: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.fanshu.monitor.f50.ufi-tools",
            kSecAttrAccount as String: network,
            kSecAttrSynchronizable as String: false
        ]
    }

    func load(for network: String) throws -> String? {
        try Task.checkCancellation()
        var request = query(network)
        let context = LAContext()
        context.interactionNotAllowed = true
        request[kSecUseAuthenticationContext as String] = context
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure.keychain(status) }
        guard let data = value as? Data, let password = String(data: data, encoding: .utf8),
              !password.isEmpty else { throw Failure.invalidData }
        return password
    }

    func save(_ password: String, for network: String) throws {
        try Task.checkCancellation()
        let data = Data(password.utf8)
        var attributes = query(network)
        attributes[kSecAttrLabel as String] = "番薯Monitor · F50 UFI-TOOLS"
        attributes[kSecValueData as String] = data
        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query(network) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw Failure.keychain(status) }
    }

    func remove(for network: String) throws {
        let status = SecItemDelete(query(network) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain(status) }
    }
}
