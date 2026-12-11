import Foundation
import Security

/// 登录钥匙串（旧式钥匙串）的弹窗控制。
///
/// 访问"不信任本 App 的条目"或"已锁定的钥匙串"时系统会弹窗要密码。
/// kSecUseAuthenticationUIFail 和 LAContext.interactionNotAllowed 实测都拦不住，
/// 只有 SecKeychainSetUserInteractionAllowed(false) 能让它直接返回错误。
/// 该函数已被标记弃用，这里通过 dlsym 调用以免产生编译警告。
enum KeychainInteraction {
    /// 不允许弹窗地执行一次钥匙串操作；找不到开关函数时不冒险，直接返回 errSecInteractionNotAllowed。
    static func silently(_ body: () -> OSStatus) -> OSStatus {
        guard let setAllowed = setUserInteractionAllowed else { return errSecInteractionNotAllowed }
        _ = setAllowed(0)
        defer { _ = setAllowed(1) }
        return body()
    }

    private static let setUserInteractionAllowed: (@convention(c) (UInt8) -> Int32)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SecKeychainSetUserInteractionAllowed") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (UInt8) -> Int32).self)
    }()
}
