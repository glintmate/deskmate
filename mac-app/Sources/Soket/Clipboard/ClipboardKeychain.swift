import CryptoKit
import Foundation
import Security
import SoketCore

/// 剪贴板历史密钥的钥匙串存取。所有操作都保证不弹出系统授权窗口，
/// 需要用户授权时直接返回"不可用"，由 ClipboardKeyResolver 改用本地密钥文件。
enum ClipboardKeychain {
    static let service = "com.soket.menubar.clipboard"
    static let account = "history-encryption-key"

    /// 按优先级排列：Data Protection 钥匙串（需要正式签名的 entitlement）→ 登录钥匙串。
    static func backends() -> [ClipboardKeyBackend] {
        [KeychainBackend(dataProtection: true), KeychainBackend(dataProtection: false)]
    }

    static func loadOrCreateKey() throws -> (key: SymmetricKey, source: ClipboardKeySource) {
        try ClipboardKeyResolver(backends: backends(), fileURL: ClipboardKeyResolver.defaultFileURL()).resolve()
    }
}

private struct KeychainBackend: ClipboardKeyBackend {
    let dataProtection: Bool
    var source: ClipboardKeySource { dataProtection ? .dataProtectionKeychain : .loginKeychain }

    private static let errSecMissingEntitlement: OSStatus = -34018

    private func baseQuery() -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: ClipboardKeychain.service,
            kSecAttrAccount as String: ClipboardKeychain.account,
        ]
        if dataProtection { q[kSecUseDataProtectionKeychain as String] = true }
        return q
    }

    func read() -> ClipboardKeyLookup {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = withoutUserInteraction { SecItemCopyMatching(query as CFDictionary, &result) }
        switch status {
        case errSecSuccess:
            return (result as? Data).map(ClipboardKeyLookup.found) ?? .unavailable
        case errSecItemNotFound:
            return .notFound
        case Self.errSecMissingEntitlement where dataProtection:
            // 没有 entitlement 时这个钥匙串根本不可用，视为"没有"，继续尝试下一个
            return .notFound
        default:
            NSLog("%@", "我的工具[剪贴板] 钥匙串无法静默读取（\(status)），改用本地密钥文件")
            return .unavailable
        }
    }

    func create(_ key: Data) -> Bool {
        var add = baseQuery()
        add[kSecValueData as String] = key
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        add[kSecAttrLabel as String] = L("我的工具 剪贴板历史加密密钥")
        return withoutUserInteraction { SecItemAdd(add as CFDictionary, nil) } == errSecSuccess
    }

    private func withoutUserInteraction(_ body: () -> OSStatus) -> OSStatus {
        if dataProtection { return body() } // Data Protection 钥匙串不会弹这类窗口
        return KeychainInteraction.silently(body)
    }
}
