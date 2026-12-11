import Foundation

/// 追问输入框里以 / 开头的命令（只是本地操作，不会交给模型执行任何东西）。
public struct ChatSlashCommand: Equatable, Sendable {
    /// 完整命令，比如 "/compact"。
    public let name: String
    /// 别名，比如 "/压缩"。
    public let aliases: [String]
    /// 参数提示，比如 "[重点]"。
    public let argument: String?
    /// 说明（界面文字的 key，由 App 本地化）。
    public let summary: String

    public static let compact = ChatSlashCommand(name: "/compact", aliases: ["/压缩"], argument: "[重点]",
                                                 summary: "压缩上下文：把较早的问答写成摘要，省流量和算力")
    public static let all: [ChatSlashCommand] = [.compact]

    /// 输入框内容对应的联想：以 / 开头、还没打空格时，按前缀匹配命令名或别名。
    public static func suggestions(for text: String) -> [ChatSlashCommand] {
        let typed = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard typed.hasPrefix("/"), !typed.contains(where: \.isWhitespace) else { return [] }
        return all.filter { cmd in
            ([cmd.name] + cmd.aliases).map { $0.lowercased() }.contains { $0.hasPrefix(typed) && $0 != typed }
        }
    }
}
