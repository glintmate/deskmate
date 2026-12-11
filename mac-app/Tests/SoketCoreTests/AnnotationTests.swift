import CoreGraphics
import Foundation
import Testing
@testable import SoketCore

@Suite struct AnnotationTests {
    @Test func rectangleHitOnBorderOnly() {
        let a = Annotation(shape: .rectangle(CGRect(x: 100, y: 100, width: 200, height: 100)), color: .red, width: 2)
        #expect(a.hitTest(CGPoint(x: 101, y: 150)))
        #expect(a.hitTest(CGPoint(x: 200, y: 199)))
        #expect(!a.hitTest(CGPoint(x: 200, y: 150)))
        #expect(!a.hitTest(CGPoint(x: 50, y: 50)))
    }

    @Test func ellipseArrowPenNumberTextHits() {
        let e = Annotation(shape: .ellipse(CGRect(x: 0, y: 0, width: 200, height: 100)), color: .red, width: 2)
        #expect(e.hitTest(CGPoint(x: 100, y: 1)))
        #expect(!e.hitTest(CGPoint(x: 100, y: 50)))

        let arrow = Annotation(shape: .arrow(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 100, y: 100)), color: .red, width: 4)
        #expect(arrow.hitTest(CGPoint(x: 52, y: 49)))
        #expect(!arrow.hitTest(CGPoint(x: 80, y: 20)))

        let pen = Annotation(shape: .pen([CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 10, y: 10)]), color: .red, width: 2)
        #expect(pen.hitTest(CGPoint(x: 11, y: 5)))
        #expect(!pen.hitTest(CGPoint(x: 30, y: 30)))

        let n = Annotation(shape: .number(1, center: CGPoint(x: 50, y: 50), diameter: 28), color: .red, width: 0)
        #expect(n.hitTest(CGPoint(x: 60, y: 55)))

        let t = Annotation(shape: .text("你好", origin: CGPoint(x: 10, y: 10), fontSize: 22, size: CGSize(width: 44, height: 26)), color: .red, width: 0)
        #expect(t.hitTest(CGPoint(x: 30, y: 20)))
        #expect(!t.hitTest(CGPoint(x: 100, y: 100)))
    }

    @Test func offsetMovesAllGeometry() {
        let pen = Annotation(shape: .pen([CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4)]), color: .blue, width: 2)
        let moved = pen.offsetBy(dx: 10, dy: -1)
        #expect(moved.shape == .pen([CGPoint(x: 11, y: 1), CGPoint(x: 13, y: 3)]))
        #expect(moved.id == pen.id)
        let arrow = Annotation(shape: .arrow(from: .zero, to: CGPoint(x: 5, y: 5)), color: .blue, width: 2).offsetBy(dx: 1, dy: 1)
        #expect(arrow.shape == .arrow(from: CGPoint(x: 1, y: 1), to: CGPoint(x: 6, y: 6)))
    }

    @Test func arrowHeadPointsAtTarget() {
        let g = ArrowGeometry.geometry(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 100, y: 0), lineWidth: 4)
        #expect(g.head.count == 3)
        #expect(g.head[0] == CGPoint(x: 100, y: 0))
        #expect(g.shaftEnd.x < 100 && g.shaftEnd.x > 80)
        #expect(ArrowGeometry.geometry(from: .zero, to: .zero, lineWidth: 4).head.isEmpty)
    }

    @Test func historyUndoRedo() {
        var h = AnnotationHistory()
        #expect(!h.canUndo)
        let a = Annotation(shape: .number(h.nextNumber, center: .zero, diameter: 20), color: .red, width: 0)
        h.append(a)
        #expect(h.nextNumber == 2)
        let b = Annotation(shape: .number(h.nextNumber, center: CGPoint(x: 50, y: 50), diameter: 20), color: .red, width: 0)
        h.append(b)
        #expect(h.items.count == 2)
        h.undo()
        #expect(h.items == [a])
        #expect(h.nextNumber == 2)
        h.redo()
        #expect(h.items == [a, b])
        h.undo()
        h.append(Annotation(shape: .rectangle(.zero), color: .red, width: 2))
        #expect(!h.canRedo)
        // 无变化的提交不产生撤销步骤
        let before = h.items
        h.commit(before)
        h.undo()
        #expect(h.items == [a])
    }

    @Test func topmostHitRespectsToolFilter() {
        var h = AnnotationHistory()
        let r1 = Annotation(shape: .rectangle(CGRect(x: 0, y: 0, width: 100, height: 100)), color: .red, width: 2)
        let r2 = Annotation(shape: .rectangle(CGRect(x: 0, y: 0, width: 100, height: 100)), color: .blue, width: 2)
        let arrow = Annotation(shape: .arrow(from: CGPoint(x: 0, y: 50), to: CGPoint(x: 100, y: 50)), color: .red, width: 2)
        h.append(r1); h.append(r2); h.append(arrow)
        #expect(h.topmostIndex(at: CGPoint(x: 0, y: 50), tool: .rectangle) == 1)
        #expect(h.topmostIndex(at: CGPoint(x: 0, y: 50), tool: .arrow) == 2)
        #expect(h.topmostIndex(at: CGPoint(x: 0, y: 50), tool: .ellipse) == nil)
    }

    @Test func colorLightness() {
        #expect(RGBAColor.white.isLight)
        #expect(RGBAColor.yellow.isLight)
        #expect(!RGBAColor.red.isLight)
        #expect(!RGBAColor.black.isLight)
    }
}

@Suite struct HotkeyTests {
    @Test func defaultsAndDisplay() {
        #expect(HotkeyAction.region.defaultCombo.displayString == "⌥⇧A")
        #expect(HotkeyAction.fullscreen.defaultCombo.displayString == "⌥⇧S")
        #expect(HotkeyAction.window.defaultCombo.displayString == "⌥⇧W")
        #expect(HotkeyAction.region.defaultCombo.menuKeyEquivalent == "a")
    }

    @Test func cocoaFlagConversion() {
        let raw = CocoaModifier.command | CocoaModifier.shift | (1 << 16) // 附带 capsLock 位应被忽略
        let c = HotkeyCombo(keyCode: 0x01, cocoaModifierFlags: raw)
        #expect(c.modifiers == CarbonModifier.command | CarbonModifier.shift)
        #expect(c.displayString == "⇧⌘S")
        #expect(c.cocoaModifierFlags == CocoaModifier.command | CocoaModifier.shift)
    }

    @Test func validation() {
        #expect(!HotkeyCombo(keyCode: 0, modifiers: 0).isValidGlobalHotkey)
        #expect(!HotkeyCombo(keyCode: 0, modifiers: CarbonModifier.shift).isValidGlobalHotkey)
        #expect(HotkeyCombo(keyCode: 0, modifiers: CarbonModifier.control).isValidGlobalHotkey)
        #expect(HotkeyCombo(keyCode: 0x7A, modifiers: CarbonModifier.shift).isValidGlobalHotkey) // ⇧F1
        #expect(KeyCodes.name(for: 0x7A) == "F1")
        #expect(KeyCodes.isModifierKey(0x38))
    }

    @Test func codableRoundTrip() throws {
        let dict = ["region": HotkeyCombo(keyCode: 0x00, modifiers: CarbonModifier.option | CarbonModifier.shift)]
        let data = try JSONEncoder().encode(dict)
        let back = try JSONDecoder().decode([String: HotkeyCombo].self, from: data)
        #expect(back == dict)
    }
}

@Suite struct FormattingTests {
    @Test func relativeTime() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(RelativeTime.string(for: now.addingTimeInterval(-10), now: now) == "刚刚")
        #expect(RelativeTime.string(for: now.addingTimeInterval(-300), now: now) == "5 分钟前")
        #expect(RelativeTime.string(for: now.addingTimeInterval(-7200), now: now) == "2 小时前")
        #expect(RelativeTime.string(for: now.addingTimeInterval(-86400 * 1.5), now: now) == "昨天")
        #expect(RelativeTime.string(for: now.addingTimeInterval(-86400 * 3), now: now) == "3 天前")
    }

    @Test func fileName() {
        let tz = TimeZone(identifier: "Asia/Shanghai")!
        let date = Date(timeIntervalSince1970: 1_789_376_707.123)   // 2026-09-14T09:05:07.123Z
        #expect(ScreenshotFileName.make(date: date, timeZone: tz) == "我的工具截图 2026-09-14 17.05.07.png")
    }
}
