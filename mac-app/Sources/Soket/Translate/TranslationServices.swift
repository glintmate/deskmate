import AppKit
import AVFoundation
import CoreServices
import SoketCore
import SwiftUI
import Translation

// MARK: - 系统翻译（不联网）

enum TranslateFailure: LocalizedError {
    case unsupportedOS
    case unsupportedPair(source: String, target: String)
    case languageNotReady(source: String, target: String)

    var errorDescription: String? {
        switch self {
        case let .languageNotReady(s, t):
            return L("%@ → %@ 的语言包还没下载好。", TranslateLanguage.shortName(s), TranslateLanguage.shortName(t))
                + L("请到 系统设置 → 通用 → 语言与地区 → 翻译语言 查看下载进度；使用代理时，可以让 Apple 的域名直连。")
        case .unsupportedOS:
            return L("系统翻译需要 macOS 15 或更高版本")
        case let .unsupportedPair(s, t):
            return L("系统翻译暂不支持 %@ → %@", TranslateLanguage.shortName(s), TranslateLanguage.shortName(t))
        }
    }
}

/// Apple 的 Translation 框架。
///
/// - 语言包已下载（macOS 26+）：直接创建 `TranslationSession(installedSource:target:)`，不依赖界面。
/// - 语言包没下载或 macOS 15：只能通过 SwiftUI 的 `.translationTask` 拿到 session，
///   系统会在宿主窗口上弹出下载提示。所以 `hostView` 必须放进一个正在显示的窗口（翻译弹窗）。
@MainActor
final class AppleTranslator {
    let hostView: NSView
    private let bridge: AnyObject?

    init() {
        if #available(macOS 15.0, *) {
            let model = TranslationBridgeModel()
            bridge = model
            hostView = NSHostingView(rootView: TranslationBridgeView(model: model))
        } else {
            bridge = nil
            hostView = NSView()
        }
        hostView.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
    }

    func translate(_ text: String, from source: String, to target: String) async throws -> String {
        guard #available(macOS 15.0, *), let model = bridge as? TranslationBridgeModel else {
            throw TranslateFailure.unsupportedOS
        }
        let s = Locale.Language(identifier: source)
        let t = Locale.Language(identifier: target)
        let status = await LanguageAvailability().status(from: s, to: t)
        if status == .unsupported {
            throw TranslateFailure.unsupportedPair(source: source, target: target)
        }
        if status == .installed, #available(macOS 26.0, *) {
            let session = TranslationSession(installedSource: s, target: t)
            return try await session.translate(text).targetText
        }
        // 语言包没下载：系统会在弹窗上显示下载提示，translate 要等下载完成才返回。
        // 网络不通（例如代理拦住了 Apple 的资源服务器）时可能永远等不到，所以设个上限。
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await model.translate(text, source: s, target: t) }
            group.addTask {
                try await Task.sleep(nanoseconds: Self.downloadWaitLimit * 1_000_000_000)
                throw TranslateFailure.languageNotReady(source: source, target: target)
            }
            defer {
                group.cancelAll()
                model.cancel()
            }
            return try await group.next()!
        }
    }

    /// 等待语言包下载的最长秒数。
    static let downloadWaitLimit: UInt64 = 45

    /// 弹窗关闭时取消还在等待的翻译。
    func cancelPending() {
        if #available(macOS 15.0, *) { (bridge as? TranslationBridgeModel)?.cancel() }
    }
}

@available(macOS 15.0, *)
@MainActor
final class TranslationBridgeModel: ObservableObject {
    @Published var configuration: TranslationSession.Configuration?
    private var pending: (text: String, continuation: CheckedContinuation<String, Error>)?

    func translate(_ text: String, source: Locale.Language, target: Locale.Language) async throws -> String {
        cancel()
        return try await withCheckedThrowingContinuation { c in
            pending = (text, c)
            if configuration?.source == source, configuration?.target == target {
                configuration?.invalidate()  // 同一语言对：让 translationTask 再执行一次
            } else {
                configuration = .init(source: source, target: target)
            }
        }
    }

    func run(_ session: TranslationSession) async {
        guard let job = pending else { return }
        pending = nil
        do {
            let response = try await session.translate(job.text)
            job.continuation.resume(returning: response.targetText)
        } catch {
            job.continuation.resume(throwing: error)
        }
    }

    func cancel() {
        pending?.continuation.resume(throwing: CancellationError())
        pending = nil
    }
}

@available(macOS 15.0, *)
struct TranslationBridgeView: View {
    @ObservedObject var model: TranslationBridgeModel

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .translationTask(model.configuration) { session in
                await model.run(session)
            }
    }
}

// MARK: - 系统词典（不联网）

enum DictionaryLookup {
    /// 查系统"词典"App 里启用的词典；词头对不上（系统给的近似词条）时返回 nil。
    static func lookup(_ text: String) -> DictionaryEntry? {
        let cf = text as CFString
        let range = CFRange(location: 0, length: CFStringGetLength(cf))
        guard let raw = DCSCopyTextDefinition(nil, cf, range)?.takeRetainedValue() else { return nil }
        return DictionaryEntry.parse(raw as String, query: text)
    }
}

// MARK: - 朗读（不联网）

@MainActor
final class SpeechPlayer {
    static let shared = SpeechPlayer()
    private let synthesizer = AVSpeechSynthesizer()

    /// - Parameter language: BCP-47，如 "en-US"、"en-GB"、"zh-Hans"、"ja"
    func speak(_ text: String, language: String, slow: Bool = false) {
        synthesizer.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.bestVoice(for: Self.voiceLanguage(language))
        if slow { utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.85 }
        synthesizer.speak(utterance)
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
    }

    /// 翻译用的语言代码 → 系统语音的地区代码。
    static func voiceLanguage(_ code: String) -> String {
        switch code {
        case "zh-Hans": return "zh-CN"
        case "zh-Hant": return "zh-TW"
        case "en": return "en-US"
        case "ja": return "ja-JP"
        case "ko": return "ko-KR"
        case "fr": return "fr-FR"
        case "de": return "de-DE"
        case "es": return "es-ES"
        case "it": return "it-IT"
        case "pt": return "pt-BR"
        case "ru": return "ru-RU"
        default: return code
        }
    }

    /// 同一地区里挑最自然的语音：先比音质（高级 > 增强 > 默认），同音质再比语音家族。
    /// 只装了默认语音的 Mac 上，Eloquence（Eddy、Grandpa…）和老式语音（Fred、Ralph…）
    /// 与 Samantha 同为"默认"音质，系统列表的顺序又不固定，不比家族就可能挑到它们，读起来很怪。
    static func bestVoice(for language: String) -> AVSpeechSynthesisVoice? {
        let base = TranslateLanguage.base(language)
        let all = AVSpeechSynthesisVoice.speechVoices().filter {
            !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.voiceTraits.contains(.isPersonalVoice)
        }
        let exact = all.filter { $0.language == language }
        let candidates = exact.isEmpty ? all.filter { $0.language.hasPrefix(base) } : exact
        if let best = candidates.max(by: { rank($0) < rank($1) }), familyScore(best) > 0 { return best }
        return AVSpeechSynthesisVoice(language: language) ?? candidates.first
    }

    private static func rank(_ voice: AVSpeechSynthesisVoice) -> (Int, Int) {
        (voice.quality.rawValue, familyScore(voice))
    }

    /// 2：系统主力语音（Siri / Samantha / 婷婷 等）；1：其他（第三方）；0：Eloquence 和老式合成语音。
    static func familyScore(_ voice: AVSpeechSynthesisVoice) -> Int {
        let id = voice.identifier
        if id.hasPrefix("com.apple.voice.") || id.hasPrefix("com.apple.ttsbundle.siri") { return 2 }
        if id.hasPrefix("com.apple.eloquence.") || id.hasPrefix("com.apple.speech.synthesis.voice.") { return 0 }
        return 1
    }
}
