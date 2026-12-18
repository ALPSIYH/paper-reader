#if os(iOS)
import Foundation
import Security

/// Keep existing iPhone DeepSeek credentials in their original device-only
/// Keychain item. Other accounts have their own app-private namespace.
enum MobileCredentials {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "io.github.alpsiyh.paperreader.ios.providers",
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    static func read(service: String, account: String) -> String {
        guard service == LLMKeychain.service, !account.isEmpty else { return "" }
        if account == "deepseek" { return APIKeyStore.load() }
        var request = query(account)
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func write(service: String, account: String, value: String) -> Bool {
        guard service == LLMKeychain.service, !account.isEmpty else { return false }
        if account == "deepseek" {
            do { try APIKeyStore.save(value); return true } catch { return false }
        }
        let request = query(account)
        if value.isEmpty {
            let result = SecItemDelete(request as CFDictionary)
            return result == errSecSuccess || result == errSecItemNotFound
        }
        let attrs: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let result = SecItemUpdate(request as CFDictionary, attrs as CFDictionary)
        if result == errSecItemNotFound {
            return SecItemAdd(request.merging(attrs) { _, new in new } as CFDictionary, nil) == errSecSuccess
        }
        return result == errSecSuccess
    }
}

extension CoreApp {
    /// Call this after editing credentials through the device's own settings UI.
    public func mobileCredentialsChanged() {
        NotesAskInfo.forget()
        SynthEngine.forgetKey()
        CoreSynth.shared(self).resetCloud()
    }
}
#endif
