import Foundation
import Security

public enum KeychainHelper {
    public static let rcloneServiceName = "SafeSyncMac-rclone"
    public static let rcloneAccountName = "rclone-config-pass"

    public static func storeRcloneConfigPassword(_ password: String) -> OSStatus {
        let data = Data(password.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: rcloneServiceName,
            kSecAttrAccount as String: rcloneAccountName
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var newItem = query
            newItem[kSecValueData as String] = data
            return SecItemAdd(newItem as CFDictionary, nil)
        }
        return status
    }

    public static func hasRcloneConfigPassword() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: rcloneServiceName,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true
        ]
        var result: AnyObject?
        return SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess
    }

    public static func rclonePasswordCommand() -> String {
        "security find-generic-password -s \(rcloneServiceName) -w"
    }

    /// Returns environment dictionary injecting `RCLONE_PASSWORD_COMMAND` when the Keychain item exists.
    public static func rcloneEnvironment(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        if hasRcloneConfigPassword() {
            env["RCLONE_PASSWORD_COMMAND"] = rclonePasswordCommand()
        }
        return env
    }
}
