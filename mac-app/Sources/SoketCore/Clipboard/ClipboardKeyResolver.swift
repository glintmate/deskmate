import CryptoKit
import Foundation

/// 剪贴板历史密钥保存在哪里。
public enum ClipboardKeySource: String, Sendable {
    case dataProtectionKeychain
    case loginKeychain
    case file
}

/// 钥匙串读取结果。`unavailable` 表示无法在不打扰用户的前提下读取（需要弹窗授权、钥匙串已锁定、缺少权限等）。
public enum ClipboardKeyLookup: Equatable, Sendable {
    case found(Data)
    case notFound
    case unavailable
}

/// 一个密钥存放位置。实现方必须保证：任何情况下都不弹出系统授权窗口。
public protocol ClipboardKeyBackend {
    var source: ClipboardKeySource { get }
    func read() -> ClipboardKeyLookup
    /// 写入新密钥；无法静默写入时返回 false。
    func create(_ key: Data) -> Bool
}

/// 选择密钥来源，原则是"绝不因为密钥打扰用户"：
/// 1. 本地密钥文件已存在 → 直接使用（之前已经退回过文件，保持一致，避免反复切换导致历史丢失）
/// 2. 依次静默读取钥匙串 → 读到就用
/// 3. 某个钥匙串里有密钥但无法静默读取 → 不再尝试写钥匙串，改用文件密钥
/// 4. 都没有 → 依次尝试静默写入钥匙串，全部失败时改用文件密钥
public struct ClipboardKeyResolver {
    public let backends: [ClipboardKeyBackend]
    public let fileURL: URL

    public init(backends: [ClipboardKeyBackend], fileURL: URL) {
        self.backends = backends
        self.fileURL = fileURL
    }

    public static func defaultFileURL(directory: URL = ClipboardStore.defaultDirectory) -> URL {
        directory.appendingPathComponent("history.key")
    }

    public func resolve() throws -> (key: SymmetricKey, source: ClipboardKeySource) {
        if let data = try? Data(contentsOf: fileURL), data.count == 32 {
            return (SymmetricKey(data: data), .file)
        }

        var blocked = false
        for backend in backends {
            switch backend.read() {
            case .found(let data) where data.count == 32:
                return (SymmetricKey(data: data), backend.source)
            case .found, .unavailable:
                blocked = true
            case .notFound:
                continue
            }
        }

        let key = ClipboardCrypto.newKey()
        let raw = key.withUnsafeBytes { Data($0) }
        if !blocked {
            for backend in backends where backend.create(raw) {
                return (key, backend.source)
            }
        }
        try Self.writeKeyFile(raw, to: fileURL)
        return (key, .file)
    }

    /// 密钥文件：目录 700、文件 600，并排除在时间机器备份之外，备份里只有密文、没有密钥。
    static func writeKeyFile(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        try data.write(to: url, options: [.atomic])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
    }
}
