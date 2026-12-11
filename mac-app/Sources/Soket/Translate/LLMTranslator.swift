import Foundation
import Security
import os
import SoketCore

/// 大模型接口的 API Key 存在登录钥匙串里，不写进偏好设置文件。
///
/// 避免反复要密码：
/// - 每次启动最多真正读一次钥匙串，之后用内存里的值
/// - "是否已保存"只查条目属性（不解密），永远不会弹窗
/// - 先静默读；只有条目不信任本 App 时才允许弹一次窗，读到后静默重建条目，让当前 App 成为创建者，以后启动也不再弹
enum LLMKeychain {
    private static let service = "Soket.LLMAPIKey"
    private static let account = "default"

    private enum Cached { case unknown, none, key(String) }
    private static let cache = OSAllocatedUnfairLock(initialState: Cached.unknown)

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func read() -> String? {
        switch cache.withLock({ $0 }) {
        case .key(let k): return k
        case .none: return nil
        case .unknown: break
        }
        var status = copyKey(interactive: false)
        if case .needsInteraction = status {
            status = copyKey(interactive: true)
            if case .found(let key) = status { reown(key) }
        }
        switch status {
        case .found(let key):
            cache.withLock { $0 = .key(key) }
            return key
        case .notFound:
            cache.withLock { $0 = .none }
            return nil
        case .needsInteraction, .failed:
            // 用户点了"拒绝"等：本次启动不再追问，下次真正用到时再试
            return nil
        }
    }

    private enum Lookup { case found(String), notFound, needsInteraction, failed }

    private static func copyKey(interactive: Bool) -> Lookup {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var ref: CFTypeRef?
        let status = interactive
            ? SecItemCopyMatching(query as CFDictionary, &ref)
            : KeychainInteraction.silently { SecItemCopyMatching(query as CFDictionary, &ref) }
        switch status {
        case errSecSuccess:
            guard let data = ref as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty else { return .notFound }
            return .found(key)
        case errSecItemNotFound: return .notFound
        case errSecInteractionNotAllowed, errSecAuthFailed: return .needsInteraction
        default: return interactive ? .failed : .needsInteraction
        }
    }

    /// 静默删掉旧条目、用当前 App 重建：创建者自动受信任，以后读取不再弹窗。删不掉就算了。
    private static func reown(_ key: String) {
        let deleted = KeychainInteraction.silently { SecItemDelete(baseQuery as CFDictionary) }
        guard deleted == errSecSuccess else { return }
        _ = add(key)
    }

    private static func add(_ key: String) -> Bool {
        var add = baseQuery
        add[kSecValueData as String] = Data(key.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        add[kSecAttrLabel as String] = L("我的工具 大模型 API Key")
        return KeychainInteraction.silently { SecItemAdd(add as CFDictionary, nil) } == errSecSuccess
    }

    /// 传空字符串 = 删除。
    @discardableResult
    static func write(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        // 删除自己创建的条目不会弹窗；旧版本留下的条目可能要授权一次
        let deleted = KeychainInteraction.silently { SecItemDelete(baseQuery as CFDictionary) }
        if deleted != errSecSuccess, deleted != errSecItemNotFound {
            SecItemDelete(baseQuery as CFDictionary)
        }
        guard !trimmed.isEmpty else {
            cache.withLock { $0 = .none }
            return true
        }
        let ok = add(trimmed)
        cache.withLock { $0 = ok ? .key(trimmed) : .unknown }
        return ok
    }

    /// 只查条目是否存在（不读内容），不会弹窗。
    static var hasKey: Bool {
        switch cache.withLock({ $0 }) {
        case .key: return true
        case .none: return false
        case .unknown: break
        }
        var query = baseQuery
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var ref: CFTypeRef?
        let status = KeychainInteraction.silently { SecItemCopyMatching(query as CFDictionary, &ref) }
        // 条目存在但需要授权才能读，也算"已保存"
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }
}

enum LLMTranslateError: LocalizedError {
    case notConfigured
    case http(String)
    case filtered
    case stream(String)
    case empty
    /// 400 / 422：请求参数不被接受（可能是思考开关）。
    case badRequest(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return L("还没有设置大模型的接口地址和模型名（设置 → 翻译）")
        case .http(let message): return message
        case .filtered: return L("内容被服务的安全过滤拦截")
        case .stream(let message): return message
        case .empty: return L("模型没有返回内容")
        case .badRequest(let message): return message
        }
    }
}

/// 用 OpenAI 兼容的 chat/completions 接口翻译（流式，边收边显示）。
/// 适用于 OpenAI、DeepSeek、OpenRouter、Ollama、LM Studio 以及各种兼容网关。
final class LLMTranslator: @unchecked Sendable {
    static let shared = LLMTranslator()
    /// 一次回答（正文 + 思考）最多收多少字：防止异常服务无限输出把内存撑满。
    static let maxReplyCharacters = 2_000_000

    private let session: URLSession = {
        // ephemeral：不在磁盘上留 Cookie、缓存和凭据
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 60   // 两次收到数据之间的最长等待（本机模型首字可能较慢）
        config.timeoutIntervalForResource = 180
        return URLSession(configuration: config, delegate: SameOriginRedirects(), delegateQueue: nil)
    }()

    /// 地址和模型名都填了才算配置好；Key 可以不填（本机模型通常不需要）。
    @MainActor static var isConfigured: Bool {
        let s = SettingsStore.shared
        return LLMTranslate.endpoint(from: s.translateLLMBaseURL) != nil
            && !s.translateLLMModel.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// 获取模型列表（GET {base}/models）。
    func fetchModels(baseURL: String) async throws -> [String] {
        guard let url = LLMTranslate.modelsEndpoint(from: baseURL) else { throw LLMTranslateError.notConfigured }
        var request = URLRequest(url: url, timeoutInterval: 10)
        if let key = LLMKeychain.read() {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw LLMTranslateError.http(LLMErrorMessage.describe(status: status, detail: LLMErrorMessage.message(fromBody: data)))
        }
        return LLMTranslate.parseModels(data)
    }

    /// 流式翻译。`onPartial` 在主线程收到目前为止的完整输出（未拆分）。返回最终输出。
    func translate(baseURL: String, model: String, userMessage: String,
                   onPartial: @escaping @MainActor (String) -> Void) async throws -> String {
        try await stream(baseURL: baseURL, model: model, messages: [
            ["role": "system", "content": LLMTranslate.systemPrompt],
            ["role": "user", "content": userMessage],
        ], onPartial: onPartial)
    }

    /// 发送一组消息，流式拿回文字（翻译用；思考内容忽略）。
    func stream(baseURL: String, model: String, messages: [[String: String]],
                onPartial: @escaping @MainActor (String) -> Void) async throws -> String {
        try await streamReply(baseURL: baseURL, model: model, messages: messages, thinking: .auto) { reply in
            onPartial(reply.answer)
        }.answer
    }

    /// 追问：流式拿回回答和思考过程。选了思考开/关但服务不认这个参数（400）时，去掉开关重试一次。
    func chat(baseURL: String, model: String, messages: [[String: String]], thinking: LLMThinking,
              onPartial: @escaping @MainActor (ChatReply) -> Void) async throws -> ChatReply {
        do {
            return try await streamReply(baseURL: baseURL, model: model, messages: messages, thinking: thinking, onPartial: onPartial)
        } catch LLMTranslateError.badRequest where thinking != .auto {
            var reply = try await streamReply(baseURL: baseURL, model: model, messages: messages, thinking: .auto, onPartial: onPartial)
            reply.thinkingIgnored = true
            return reply
        } catch LLMTranslateError.badRequest(let message) {
            throw LLMTranslateError.http(message)
        }
    }

    /// 只会拿回文字：请求里没有任何工具定义，返回里的工具调用字段也被忽略。
    private func streamReply(baseURL: String, model: String, messages: [[String: String]], thinking: LLMThinking,
                             onPartial: @escaping @MainActor (ChatReply) -> Void) async throws -> ChatReply {
        let model = model.trimmingCharacters(in: .whitespaces)
        guard let url = LLMTranslate.endpoint(from: baseURL), !model.isEmpty else { throw LLMTranslateError.notConfigured }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let key = LLMKeychain.read() {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = LLMTranslate.requestBody(model: model, messages: messages, thinking: thinking)

        let (bytes, response) = try await session.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            var body = Data()
            for try await b in bytes { body.append(b); if body.count > 64_000 { break } }
            let message = LLMErrorMessage.describe(status: status, detail: LLMErrorMessage.message(fromBody: body))
            if status == 400 || status == 422 { throw LLMTranslateError.badRequest(message) }
            throw LLMTranslateError.http(message)
        }

        var parser = LLMStreamParser()
        var reply = ChatReply()
        var finish: String?
        var lastPush = Date.distantPast
        for try await line in bytes.lines {
            try Task.checkCancellation()
            if reply.answer.count + reply.reasoning.count > Self.maxReplyCharacters {
                throw LLMTranslateError.stream(L("回答太长，已停止接收"))
            }
            switch parser.feed(line: line) {
            case .text(let t):
                reply.answer += t
            case .reasoning(let t):
                reply.reasoning += t
            case .finish(let reason):
                finish = reason
                continue
            case .done, nil:
                continue
            case .error(let message):
                throw LLMTranslateError.stream(message)
            }
            // 限制刷新频率，避免每个字都重排弹窗
            if Date().timeIntervalSince(lastPush) > 0.08 {
                lastPush = Date()
                let snapshot = reply
                await onPartial(snapshot)
            }
        }
        if finish == "content_filter", reply.answer.isEmpty { throw LLMTranslateError.filtered }
        if reply.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw LLMTranslateError.empty }
        return reply
    }
}

/// 只跟随同一来源内的跳转。跳到别的主机时，307/308 会把请求体（选中的文字）和自己加的
/// Authorization 头原样发过去，所以一律不跟随（请求会以 3xx 结束，界面显示"请求失败"）。
private final class SameOriginRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let from = task.originalRequest?.url, let to = request.url, LLMTranslate.isSameOrigin(from, to) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

/// 追问的回答：正文 + 思考过程。
struct ChatReply: Sendable {
    var answer = ""
    var reasoning = ""
    /// 选了思考开/关，但服务不支持这个参数，已按默认方式回答。
    var thinkingIgnored = false
}
