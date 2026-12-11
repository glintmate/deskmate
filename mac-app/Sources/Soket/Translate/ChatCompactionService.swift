import Foundation
import SoketCore

/// 请模型压缩对话（弹窗和历史窗口共用）。和追问一样：只发文字，没有工具；思考关掉，省时间。
@MainActor
enum ChatCompactionService {
    /// - Returns: nil 表示没有可压的内容。
    static func compact(selection: String, history: [ChatMessage], previous: ChatCompaction?,
                        focus: String?) async throws -> ChatCompaction? {
        let settings = SettingsStore.shared
        let language = settings.translateTargets.first ?? "zh-Hans"
        guard let request = ChatCompactor.request(language: language, selection: selection, history: history,
                                                  previous: previous, focus: focus) else { return nil }
        let reply = try await LLMTranslator.shared.chat(baseURL: settings.translateLLMBaseURL, model: settings.translateLLMModel,
                                                        messages: request.messages, thinking: .off) { _ in }
        guard let summary = ChatCompactor.clean(reply.answer) else { throw LLMTranslateError.empty }
        return ChatCompaction(summary: summary, coveredCount: request.coveredCount, tokensBefore: request.tokensBefore)
    }
}
