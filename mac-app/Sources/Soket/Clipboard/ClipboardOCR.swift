import CoreGraphics
import Foundation
import ImageIO
import os
import SoketCore
import Vision

/// 本机文字识别（Vision），串行后台队列，同一时间只处理一张图片。不联网。
final class ClipboardOCRService: @unchecked Sendable {
    enum Outcome: Sendable {
        case text(String)
        case failed
        /// 识别被取消（关闭了文字识别），结果应直接丢弃
        case cancelled
    }

    static let languages = ["zh-Hans", "zh-Hant", "en-US"]
    static let maxSide = 4096

    private let queue = DispatchQueue(label: "com.soket.menubar.clipboard.ocr", qos: .utility)
    private let generation = OSAllocatedUnfairLock(initialState: 0)

    /// 让已排队但还没开始的任务全部作废。
    func cancelPending() {
        generation.withLock { $0 += 1 }
    }

    /// 排队识别。`loadPNG` 在后台队列调用（读取并解密图片），`completion` 在主线程调用。
    func enqueue(loadPNG: @escaping @Sendable () -> Data?,
                 completion: @escaping @MainActor @Sendable (Outcome) -> Void) {
        let token = generation.withLock { $0 }
        queue.async { [generation] in
            let outcome: Outcome
            if generation.withLock({ $0 }) != token {
                outcome = .cancelled
            } else if let png = loadPNG(), let text = try? Self.recognizeText(inImageData: png) {
                outcome = generation.withLock({ $0 }) == token ? .text(text) : .cancelled
            } else {
                outcome = .failed
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { completion(outcome) }
            }
        }
    }

    /// 同步识别（请在后台线程调用）。超大图片先缩小到最长边 4096 像素再识别。
    static func recognizeText(inImageData data: Data) throws -> String {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { throw CocoaError(.fileReadCorruptFile) }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let h = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let image: CGImage?
        if let side = ClipboardOCRText.downscaledMaxSide(width: w, height: h, maxSide: maxSide) {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        } else {
            image = CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
        guard let image else { throw CocoaError(.fileReadCorruptFile) }
        return try recognizeText(in: image)
    }

    static func recognizeText(in image: CGImage) throws -> String {
        func run(languages: [String]) throws -> [VNRecognizedTextObservation] {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = languages
            request.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            try handler.perform([request])
            return request.results ?? []
        }
        let observations: [VNRecognizedTextObservation]
        do {
            observations = try run(languages: languages)
        } catch {
            // 个别系统版本不支持同时指定简体和繁体时，退回简体 + 英文
            observations = try run(languages: ["zh-Hans", "en-US"])
        }
        // Vision 坐标原点在左下：按从上到下、从左到右排列
        let sorted = observations.sorted { a, b in
            let ay = a.boundingBox.midY, by = b.boundingBox.midY
            if abs(ay - by) > min(a.boundingBox.height, b.boundingBox.height) / 2 { return ay > by }
            return a.boundingBox.minX < b.boundingBox.minX
        }
        let lines = sorted.compactMap { $0.topCandidates(1).first?.string }
        return ClipboardOCRText.normalize(lines.joined(separator: "\n"))
    }
}
