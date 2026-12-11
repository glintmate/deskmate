import AppKit
import ApplicationServices
import ScreenCaptureKit
import SoketCore
import Vision

/// 鼠标下取到的一段文字（词、句或行）。
struct TextSpan: Equatable {
    var text: String
    /// 在屏幕上的矩形（AppKit 坐标，y 向上），用于高亮和摆放弹窗。多行时是外接矩形。
    var rect: CGRect?
}

/// 鼠标下取到的内容：一定有词，句和行能取到时一并给出，供弹窗切换范围。
struct PointedWord: Equatable {
    enum Source { case accessibility, ocr }

    var spans: [LookupScope: TextSpan]
    var source: Source

    var word: TextSpan { spans[.word]! }
    var text: String { word.text }
    var rect: CGRect? { word.rect }

    /// 可切换的范围（按 词 → 句 → 行），内容和上一级相同的不重复列出。
    var availableScopes: [LookupScope] {
        var result: [LookupScope] = []
        var seen: Set<String> = []
        for scope in LookupScope.allCases {
            guard let span = spans[scope], seen.insert(span.text).inserted else { continue }
            result.append(scope)
        }
        return result
    }
}

/// 取鼠标下的词：先走辅助功能接口（准、快、不需要截屏），取不到再截鼠标附近一小块屏幕做文字识别。
@MainActor
final class WordAtPointGrabber {
    /// 已经打开过 Chromium/Electron 无障碍树的进程，每个只设置一次。
    private var enabledPIDs: Set<pid_t> = []
    /// 截屏时要排除的本 App 窗口（翻译弹窗、高亮框），否则会把自己识别进去。
    var excludedWindowNumbers: () -> [Int] = { [] }

    func word(atAppKit point: NSPoint) async -> PointedWord? {
        let cg = Self.cgPoint(point)
        let primary = Self.primaryHeight
        let enabled = enabledPIDs
        // 辅助功能接口是同步 IPC，放到后台线程，目标 App 卡住时不连累菜单栏
        let (pid, word) = await Task.detached(priority: .userInitiated) { () -> (pid_t?, PointedWord?) in
            let pid = Self.pidOfElement(atCG: cg)
            if let pid, !enabled.contains(pid) { Self.enableManualAccessibility(pid: pid) }
            return (pid, Self.wordViaAccessibility(atCG: cg, primaryHeight: primary))
        }.value
        if let pid { enabledPIDs.insert(pid) }
        if let word { return word }
        return await wordViaOCR(atCG: cg)
    }

    // MARK: - 坐标

    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    static func cgPoint(_ p: NSPoint) -> CGPoint {
        ScreenCoordinates.cgPoint(fromAppKit: p, primaryHeight: primaryHeight)
    }

    nonisolated static func appKitRect(fromCG r: CGRect, primaryHeight: CGFloat) -> CGRect {
        ScreenCoordinates.appKitRect(fromCG: r, primaryHeight: primaryHeight)
    }

    // MARK: - 辅助功能接口

    nonisolated static func element(atCG p: CGPoint) -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.2)
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &el) == .success else { return nil }
        return el
    }

    nonisolated static func pidOfElement(atCG p: CGPoint) -> pid_t? {
        guard let el = element(atCG: p) else { return nil }
        var pid: pid_t = 0
        return AXUIElementGetPid(el, &pid) == .success ? pid : nil
    }

    /// Chrome、Electron（VS Code、Slack…）默认不向辅助功能接口暴露网页文字，设置这个属性后才会暴露。
    /// 对不支持的 App 设置会失败，没有副作用。
    nonisolated static func enableManualAccessibility(pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    nonisolated static func wordViaAccessibility(atCG p: CGPoint, primaryHeight: CGFloat) -> PointedWord? {
        guard let el = element(atCG: p) else { return nil }
        AXUIElementSetMessagingTimeout(el, 0.2)

        var subrole: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &subrole) == .success,
           (subrole as? String) == (kAXSecureTextFieldSubrole as String) { return nil }

        // 鼠标所在字符的位置
        var point = p
        guard let pointValue = AXValueCreate(.cgPoint, &point) else { return nil }
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            el, kAXRangeForPositionParameterizedAttribute as CFString, pointValue, &rangeRef) == .success,
            let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() else { return nil }
        var charRange = CFRange()
        guard AXValueGetValue(rangeRef as! AXValue, .cfRange, &charRange), charRange.location >= 0 else { return nil }

        // 取前后各 1500 个字符作为上下文（够找出所在的句子和段落）
        var total: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXNumberOfCharactersAttribute as CFString, &total)
        let count = (total as? Int) ?? (charRange.location + 1500)
        let start = max(0, charRange.location - 1500)
        let end = min(count, charRange.location + 1500)
        guard end > start, let context = string(of: el, range: CFRange(location: start, length: end - start)) else { return nil }

        let offset = charRange.location - start
        guard let term = TermTokenizer.term(in: context, atUTF16Offset: offset) else { return nil }
        let ns = context as NSString

        // 单词：在上下文里找到包含光标的那一处
        var termRange = NSRange(location: NSNotFound, length: 0)
        var search = NSRange(location: 0, length: ns.length)
        while true {
            let r = ns.range(of: term, options: [], range: search)
            guard r.location != NSNotFound else { break }
            if r.location <= offset && offset < r.location + r.length { termRange = r; break }
            search = NSRange(location: r.location + 1, length: ns.length - r.location - 1)
        }
        var wordRect: CGRect?
        if termRange.location != NSNotFound,
           let r = bounds(of: el, range: CFRange(location: start + termRange.location, length: termRange.length)) {
            // 鼠标停在行尾空白处时，系统会返回最近的字符：离单词太远就不算
            guard r.insetBy(dx: -6, dy: -4).contains(p) else { return nil }
            wordRect = r
        }
        let toAppKit = { (r: CGRect?) in r.map { appKitRect(fromCG: $0, primaryHeight: primaryHeight) } }
        var spans: [LookupScope: TextSpan] = [.word: TextSpan(text: term, rect: toAppKit(wordRect))]

        // 句子
        if let r = TextScopes.sentenceRange(in: context, atUTF16Offset: offset) {
            let text = TextScopes.joinLines(ns.substring(with: r).components(separatedBy: .newlines))
            spans[.sentence] = TextSpan(text: text, rect: toAppKit(bounds(of: el, range: CFRange(location: start + r.location, length: r.length))))
        }

        // 段落：换行符之间（文本框里的一段，表格单元格里的全部内容）
        if let r = TextScopes.paragraphRange(in: context, atUTF16Offset: offset) {
            spans[.paragraph] = TextSpan(text: ns.substring(with: r),
                                         rect: toAppKit(bounds(of: el, range: CFRange(location: start + r.location, length: r.length))))
        }

        // 行：优先用系统给的"视觉行"（包括自动折行），拿不到再按换行符切
        var lineRange: CFRange?
        var lineRef: CFTypeRef?
        if AXUIElementCopyParameterizedAttributeValue(el, kAXLineForIndexParameterizedAttribute as CFString,
                                                     charRange.location as CFNumber, &lineRef) == .success,
           let lineNumber = lineRef as? Int {
            var rangeRef2: CFTypeRef?
            var r = CFRange()
            if AXUIElementCopyParameterizedAttributeValue(el, kAXRangeForLineParameterizedAttribute as CFString,
                                                         lineNumber as CFNumber, &rangeRef2) == .success,
               let rangeRef2, CFGetTypeID(rangeRef2) == AXValueGetTypeID(),
               AXValueGetValue(rangeRef2 as! AXValue, .cfRange, &r), r.length > 0 {
                lineRange = r
            }
        }
        if lineRange == nil, let r = TextScopes.lineRange(in: context, atUTF16Offset: offset) {
            lineRange = CFRange(location: start + r.location, length: r.length)
        }
        if let lr = lineRange, let raw = string(of: el, range: lr) {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { spans[.line] = TextSpan(text: text, rect: toAppKit(bounds(of: el, range: lr))) }
        }
        return PointedWord(spans: spans, source: .accessibility)
    }

    nonisolated static func string(of el: AXUIElement, range: CFRange) -> String? {
        var r = range
        guard let value = AXValueCreate(.cfRange, &r) else { return nil }
        var ref: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            el, kAXStringForRangeParameterizedAttribute as CFString, value, &ref) == .success else { return nil }
        return ref as? String
    }

    /// 一段字符在屏幕上的外接矩形（全局 CG 坐标）。
    nonisolated static func bounds(of el: AXUIElement, range: CFRange) -> CGRect? {
        var r = range
        guard let value = AXValueCreate(.cfRange, &r) else { return nil }
        var ref: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            el, kAXBoundsForRangeParameterizedAttribute as CFString, value, &ref) == .success,
            let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(ref as! AXValue, .cgRect, &rect), rect.width > 0 else { return nil }
        return rect
    }

    // MARK: - 截屏识别

    /// 截取鼠标周围的区域（点）：要够宽才能取到整行、整句。
    static let ocrRegion = CGSize(width: 1400, height: 200)

    private func wordViaOCR(atCG p: CGPoint) async -> PointedWord? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        var displayID: CGDirectDisplayID = 0
        var found: UInt32 = 0
        guard CGGetDisplaysWithPoint(p, 1, &displayID, &found) == .success, found > 0 else { return nil }
        let bounds = CGDisplayBounds(displayID)

        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == displayID }) else { return nil }
        let excluded = Set(excludedWindowNumbers())
        let ownWindows = content.windows.filter { excluded.contains(Int($0.windowID)) }
        let filter = SCContentFilter(display: display, excludingWindows: ownWindows)

        // 以鼠标为中心的区域（全局 CG 坐标），夹在显示器内
        var region = CGRect(x: p.x - Self.ocrRegion.width / 2, y: p.y - Self.ocrRegion.height / 2,
                            width: Self.ocrRegion.width, height: Self.ocrRegion.height)
        region = region.intersection(bounds)
        guard region.width > 20, region.height > 10 else { return nil }

        let scale = CGFloat(filter.pointPixelScale > 0 ? filter.pointPixelScale : 2)
        let config = SCStreamConfiguration()
        config.sourceRect = region.offsetBy(dx: -bounds.minX, dy: -bounds.minY)  // 显示器内的坐标
        config.width = Int(region.width * scale)
        config.height = Int(region.height * scale)
        config.showsCursor = false
        config.captureResolution = .best
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else { return nil }

        // Vision 的归一化坐标：原点在左下
        let cursor = CGPoint(x: (p.x - region.minX) / region.width, y: 1 - (p.y - region.minY) / region.height)
        let primaryHeight = Self.primaryHeight
        return await Task.detached(priority: .userInitiated) {
            guard let hits = Self.recognize(in: image, at: cursor), hits[.word] != nil else { return nil }
            // 归一化矩形 → 全局 CG → AppKit
            let toAppKit = { (r: CGRect) -> CGRect in
                let cg = CGRect(x: region.minX + r.minX * region.width,
                                y: region.minY + (1 - r.maxY) * region.height,
                                width: r.width * region.width, height: r.height * region.height)
                return Self.appKitRect(fromCG: cg, primaryHeight: primaryHeight)
            }
            var spans: [LookupScope: TextSpan] = [:]
            for (scope, hit) in hits { spans[scope] = TextSpan(text: hit.text, rect: hit.box.map(toAppKit)) }
            return PointedWord(spans: spans, source: .ocr)
        }.value
    }

    /// 识别结果：每个范围的文字和归一化矩形。
    nonisolated static func recognize(in image: CGImage, at cursor: CGPoint) -> [LookupScope: (text: String, box: CGRect?)]? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // 术语、缩写、代码不要被"纠正"成常见单词
        request.usesLanguageCorrection = false
        // 中文放前面并开启自动识别语言：英文放第一位时，小字号的中文（如网页里的"已启用"标签）
        // 会被认成 "BE#" 之类的拉丁字母；自动识别对英文术语没有影响。
        // 不只用中文优先而不自动识别：那样会把 sk-IEso 认成 Sk-IESO、半角括号变全角。
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP"]
        request.automaticallyDetectsLanguage = true
        // 自动识别按整行选模型：英文为主的行里夹的中文（「翻译成」）会被认成乱码字母。
        // 同时跑一份固定中文优先的识别，按行挑认出汉字更多的那份（见 OCRText）。
        let cjkRequest = VNRecognizeTextRequest()
        cjkRequest.recognitionLevel = .accurate
        cjkRequest.usesLanguageCorrection = false
        cjkRequest.recognitionLanguages = ["zh-Hans", "en-US"]
        cjkRequest.automaticallyDetectsLanguage = false
        let handler = VNImageRequestHandler(cgImage: image)
        guard (try? handler.perform([request, cjkRequest])) != nil, let autoLines = request.results else { return nil }
        let observations = Self.mergeReadings(auto: autoLines, cjk: cjkRequest.results ?? [])

        // 鼠标所在的那一行（允许一点上下误差）
        guard let line = observations.first(where: { $0.boundingBox.insetBy(dx: 0, dy: -0.02).contains(cursor) }),
              let candidate = line.topCandidates(1).first else { return nil }
        let text = candidate.string

        // 找到鼠标横坐标落在哪个字符上
        var hitIndex: String.Index?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        var exact = false
        var i = text.startIndex
        while i < text.endIndex {
            let next = text.index(after: i)
            if let box = try? candidate.boundingBox(for: i..<next)?.boundingBox {
                if box.minX <= cursor.x && cursor.x <= box.maxX { hitIndex = i; exact = true; break }
                let d = min(abs(box.minX - cursor.x), abs(box.maxX - cursor.x))
                if d < bestDistance { bestDistance = d; hitIndex = i }
            }
            i = next
        }
        // 没落在任何字符上时，只接受离字符很近的情况（否则是在空白处）
        guard var hitIndex, exact || bestDistance < 0.005 else { return nil }
        // Vision 的"字符框"实际按空格分块：`(RAG)` 五个字符共用一个框，命中的总是第一个 `(`。
        // 找出共用同一个框的连续字符，按光标在框内的横向比例估算具体字符。
        if exact, let box = try? candidate.boundingBox(for: hitIndex..<text.index(after: hitIndex))?.boundingBox, box.width > 0 {
            var runEnd = text.index(after: hitIndex)
            while runEnd < text.endIndex,
                  let b = try? candidate.boundingBox(for: runEnd..<text.index(after: runEnd))?.boundingBox,
                  abs(b.minX - box.minX) < 0.0005, abs(b.maxX - box.maxX) < 0.0005 {
                runEnd = text.index(after: runEnd)
            }
            let n = text.distance(from: hitIndex, to: runEnd)
            if n > 1 {
                let k = min(n - 1, max(0, Int((cursor.x - box.minX) / box.width * CGFloat(n))))
                hitIndex = text.index(hitIndex, offsetBy: k)
            }
        }
        guard let term = TermTokenizer.term(in: text, at: hitIndex) else { return nil }

        var result: [LookupScope: (text: String, box: CGRect?)] = [:]
        defer {
            // 中文优先识别会把英文里的 (RAG) 认成全角（RAG），这里改回半角
            for (scope, value) in result { result[scope] = (OCRText.normalizePunctuation(value.text), value.box) }
        }
        let termBox = Self.range(of: term, in: text, containing: hitIndex).flatMap { try? candidate.boundingBox(for: $0)?.boundingBox }
        result[.word] = (term, termBox ?? line.boundingBox)

        // 表格（Excel、Numbers、网页表格）：找出鼠标所在单元格，行/句/段都只取格子里的文字。
        // 否则文字识别会把左边格子的行号、上下相邻几行的内容拼进来。
        let cell = Self.detectCell(in: image, cursor: cursor, lineHeight: line.boundingBox.height)
        var cursorLine = Self.clip(line, to: cell) ?? Self.clip(line, to: nil)!
        if !cursorLine.range.contains(hitIndex) { cursorLine = Self.clip(line, to: nil)! }
        result[.line] = (cursorLine.text, cursorLine.box)

        // 段落：同一栏（同一格）里上下紧挨着的行；句子在段落里找
        let lines = observations.compactMap { $0 === line ? cursorLine : Self.clip($0, to: cell) }
        let block = Self.paragraphBlock(around: cursorLine, in: lines)
        let (joined, ranges) = TextScopes.joinLinesWithOffsets(block.map(\.text))
        guard let lineIdx = block.firstIndex(where: { $0.observation === line }), let lineRange = ranges[lineIdx],
              !joined.isEmpty else { return result }
        result[.paragraph] = (joined, block.map(\.box).reduce(cursorLine.box) { $0.union($1) })

        let cursorOffset = lineRange.location + text.utf16.distance(from: cursorLine.textStart, to: hitIndex)
        guard let sentence = TextScopes.sentenceRange(in: joined, atUTF16Offset: min(max(cursorOffset, 0), joined.utf16.count - 1)) else {
            return result
        }
        // 句子在每一行上的部分 → 屏幕矩形的并集
        var box: CGRect?
        for (l, r) in zip(block, ranges) {
            guard let r else { continue }
            let inter = NSIntersectionRange(r, sentence)
            guard inter.length > 0 else { continue }
            let part = l.box(forTextOffset: inter.location - r.location, length: inter.length)
            box = box.map { $0.union(part) } ?? part
        }
        result[.sentence] = ((joined as NSString).substring(with: sentence), box)
        return result
    }

    /// 两种识别结果按行合并：自动识别的每一行，找中文优先结果里位置重叠的那一行，
    /// 认出的汉字更多就换成它。
    nonisolated static func mergeReadings(auto: [VNRecognizedTextObservation],
                                          cjk: [VNRecognizedTextObservation]) -> [VNRecognizedTextObservation] {
        auto.map { a in
            guard let aText = a.topCandidates(1).first?.string else { return a }
            let best = cjk.max { overlap($0.boundingBox, a.boundingBox) < overlap($1.boundingBox, a.boundingBox) }
            guard let b = best, overlap(b.boundingBox, a.boundingBox) > 0.5,
                  let bText = b.topCandidates(1).first?.string,
                  OCRText.prefersCJKReading(auto: aText, cjk: bText) else { return a }
            return b
        }
    }

    /// 两个框的交并比（0…1）。
    nonisolated static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull, i.width > 0, i.height > 0 else { return 0 }
        let inter = i.width * i.height
        return inter / (a.width * a.height + b.width * b.height - inter)
    }

    /// 识别出的一行，可能被裁到单元格内（`range` 是在原始识别文字里的范围）。
    struct OCRLine {
        let observation: VNRecognizedTextObservation
        let candidate: VNRecognizedText
        let range: Range<String.Index>
        let box: CGRect

        /// 去掉首尾空白后的起点。
        var textStart: String.Index {
            let s = candidate.string
            return s[range].firstIndex { !$0.isWhitespace } ?? range.lowerBound
        }
        var text: String { String(candidate.string[range]).trimmingCharacters(in: .whitespaces) }

        /// `text` 里一段（UTF-16 偏移）在屏幕上的矩形。
        func box(forTextOffset offset: Int, length: Int) -> CGRect {
            let u = candidate.string.utf16
            let startPos = u.distance(from: u.startIndex, to: textStart)
            let endPos = u.distance(from: u.startIndex, to: range.upperBound)
            let loPos = min(startPos + max(offset, 0), endPos)
            let hiPos = min(loPos + max(length, 0), endPos)
            guard hiPos > loPos,
                  let lo = String.Index(u.index(u.startIndex, offsetBy: loPos), within: candidate.string),
                  let hi = String.Index(u.index(u.startIndex, offsetBy: hiPos), within: candidate.string),
                  let b = try? candidate.boundingBox(for: lo..<hi)?.boundingBox else { return box }
            return b
        }
    }

    /// 把一行裁到单元格里：只留中点落在格子内的字符。完全在格子外返回 nil；`cell` 为 nil 时不裁。
    nonisolated static func clip(_ obs: VNRecognizedTextObservation, to cell: CGRect?) -> OCRLine? {
        guard let candidate = obs.topCandidates(1).first else { return nil }
        let s = candidate.string
        let full = s.startIndex..<s.endIndex
        guard let cell else { return OCRLine(observation: obs, candidate: candidate, range: full, box: obs.boundingBox) }
        let b = obs.boundingBox
        guard cell.intersects(b) else { return nil }
        if cell.insetBy(dx: -0.002, dy: -0.01).contains(b) {
            return OCRLine(observation: obs, candidate: candidate, range: full, box: b)
        }
        var first: String.Index?, last: String.Index?
        var i = s.startIndex
        while i < s.endIndex {
            let next = s.index(after: i)
            if !s[i].isWhitespace, let cb = try? candidate.boundingBox(for: i..<next)?.boundingBox,
               cell.contains(CGPoint(x: cb.midX, y: cb.midY)) {
                if first == nil { first = i }
                last = next
            }
            i = next
        }
        guard let first, let last else { return nil }
        let range = first..<last
        let box = (try? candidate.boundingBox(for: range)?.boundingBox) ?? b
        return OCRLine(observation: obs, candidate: candidate, range: range, box: box)
    }

    /// 在截图里找鼠标所在的单元格，返回 Vision 归一化坐标（原点左下）；不在表格里返回 nil。
    nonisolated static func detectCell(in image: CGImage, cursor: CGPoint, lineHeight: CGFloat) -> CGRect? {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: w * h)
        let drawn = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        // 位图内存第 0 行是图片最上面一行
        let detector = GridDetector(pixels: pixels, width: w, height: h)
        let px = Int(cursor.x * CGFloat(w)), py = Int((1 - cursor.y) * CGFloat(h))
        let minRun = max(24, Int(lineHeight * CGFloat(h) * 1.6))
        let c = detector.cell(atX: px, y: py, minRun: minRun)
        guard c.isTable else { return nil }
        let minX = CGFloat(c.left ?? 0) / CGFloat(w)
        let maxX = CGFloat(c.right ?? w) / CGFloat(w)
        let maxY = 1 - CGFloat(c.top ?? 0) / CGFloat(h)
        let minY = 1 - CGFloat(c.bottom ?? h) / CGFloat(h)
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// 与光标所在行同一栏、上下紧挨着（行间空隙小于一个行高）的行，从上到下排序。空隙更大视为分段。
    nonisolated static func paragraphBlock(around line: OCRLine, in all: [OCRLine]) -> [OCRLine] {
        let lineBox = line.box
        // 同一栏：水平方向与当前行有足够重叠
        let column = all.filter { l in
            let b = l.box
            let overlap = min(b.maxX, lineBox.maxX) - max(b.minX, lineBox.minX)
            return overlap > 0.3 * min(b.width, lineBox.width)
        }.sorted { $0.box.midY > $1.box.midY }  // Vision 坐标 y 向上：从上到下
        guard let idx = column.firstIndex(where: { $0.observation === line.observation }) else { return [line] }
        let maxGap = lineBox.height * 1.0
        var lo = idx, hi = idx
        while lo > 0, column[lo - 1].box.minY - column[lo].box.maxY < maxGap { lo -= 1 }
        while hi < column.count - 1, column[hi].box.minY - column[hi + 1].box.maxY < maxGap { hi += 1 }
        return Array(column[lo...hi])
    }

    nonisolated static func range(of term: String, in text: String, containing index: String.Index) -> Range<String.Index>? {
        var search = text.startIndex..<text.endIndex
        while let r = text.range(of: term, range: search) {
            if r.contains(index) { return r }
            search = r.upperBound..<text.endIndex
        }
        return nil
    }
}
