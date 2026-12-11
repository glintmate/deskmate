import CryptoKit
import Foundation

public enum ClipboardCrypto {
    /// AES-GCM 加密，输出 nonce + 密文 + tag 的组合格式。
    public static func seal(_ plaintext: Data, key: SymmetricKey) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: key)
        guard let combined = box.combined else { throw CocoaError(.coderInvalidValue) }
        return combined
    }

    public static func open(_ ciphertext: Data, key: SymmetricKey) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: ciphertext), using: key)
    }

    public static func newKey() -> SymmetricKey { SymmetricKey(size: .bits256) }
}

/// 加密的本地存储：
/// ```
/// <dir>/index.enc          加密的 JSON 索引（ClipboardItem 数组）
/// <dir>/blobs/<id>.bin     加密的大文本全文 / 图片 PNG
/// <dir>/blobs/<id>.thumb   加密的图片缩略图
/// ```
/// 目录权限 0700，文件 0600，写入均为原子写。
/// 状态在初始化后不变（目录、密钥），文件读写可以在后台队列进行。
public final class ClipboardStore: @unchecked Sendable {
    public let directory: URL
    private let key: SymmetricKey
    private let fm = FileManager.default
    /// 日志回调（默认 NSLog）。
    public var log: (String) -> Void = { NSLog("我的工具[剪贴板] %@", $0) }

    public enum BlobKind: String { case payload = "bin", thumbnail = "thumb" }

    private struct IndexFile: Codable {
        var version: Int
        var items: [ClipboardItem]
    }

    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/soket/clipboard", isDirectory: true)
    }

    public init(directory: URL = ClipboardStore.defaultDirectory, key: SymmetricKey) {
        self.directory = directory
        self.key = key
    }

    private var indexURL: URL { directory.appendingPathComponent("index.enc") }
    private var blobsURL: URL { directory.appendingPathComponent("blobs", isDirectory: true) }

    private func blobURL(_ id: UUID, _ kind: BlobKind) -> URL {
        blobsURL.appendingPathComponent("\(id.uuidString).\(kind.rawValue)")
    }

    public func ensureDirectories() throws {
        for dir in [directory, blobsURL] {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
    }

    private func writeSecure(_ data: Data, to url: URL) throws {
        try ensureDirectories()
        try data.write(to: url, options: [.atomic])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// 读取索引。文件不存在返回空；解密或解析失败（例如密钥丢失）时记录日志、清空旧数据并返回空，而不是崩溃。
    public func loadIndex() -> [ClipboardItem] {
        guard let encrypted = try? Data(contentsOf: indexURL) else { return [] }
        do {
            let plain = try ClipboardCrypto.open(encrypted, key: key)
            let index = try JSONDecoder().decode(IndexFile.self, from: plain)
            removeOrphanBlobs(keeping: Set(index.items.map(\.id)))
            return index.items
        } catch {
            log("无法解密或解析剪贴板历史（\(error)），将清空旧数据重新开始")
            wipe()
            return []
        }
    }

    public func saveIndex(_ items: [ClipboardItem]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .deferredToDate
        let plain = try encoder.encode(IndexFile(version: 1, items: items))
        try writeSecure(try ClipboardCrypto.seal(plain, key: key), to: indexURL)
    }

    public func saveBlob(_ data: Data, id: UUID, kind: BlobKind) throws {
        try writeSecure(try ClipboardCrypto.seal(data, key: key), to: blobURL(id, kind))
    }

    public func loadBlob(id: UUID, kind: BlobKind) -> Data? {
        guard let encrypted = try? Data(contentsOf: blobURL(id, kind)) else { return nil }
        do {
            return try ClipboardCrypto.open(encrypted, key: key)
        } catch {
            log("无法解密 blob \(id)：\(error)")
            return nil
        }
    }

    public func deleteBlobs(id: UUID) {
        try? fm.removeItem(at: blobURL(id, .payload))
        try? fm.removeItem(at: blobURL(id, .thumbnail))
    }

    /// 删除所有数据（索引与 blob）。
    public func wipe() {
        try? fm.removeItem(at: indexURL)
        try? fm.removeItem(at: blobsURL)
    }

    private func removeOrphanBlobs(keeping ids: Set<UUID>) {
        guard let files = try? fm.contentsOfDirectory(atPath: blobsURL.path) else { return }
        for name in files {
            let stem = (name as NSString).deletingPathExtension
            if let id = UUID(uuidString: stem), ids.contains(id) { continue }
            try? fm.removeItem(at: blobsURL.appendingPathComponent(name))
        }
    }
}
