// 离屏渲染与交互检查（不显示任何窗口、不需要屏幕录制权限）。
// 用法：scripts/render-check.sh
// 把 App 源码（除 main.swift）与本文件一起编译，验证坐标方向、Retina 像素、导出、放大镜和编辑状态机。
import AppKit
import SoketCore

var failures = 0
func check(_ cond: Bool, _ msg: String) {
    print((cond ? "PASS " : "FAIL ") + msg)
    if !cond { failures += 1 }
}

// 200x100 像素 = 100x50 点（scale 2）。四象限：左上红、右上绿、左下蓝、右下白
func makeImage() -> CGImage {
    let w = 200, h = 100
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    // CGContext 原点左下：y>=50 是图像上半部
    ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 50, width: 100, height: 50))
    ctx.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 100, y: 50, width: 100, height: 50))
    ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 50))
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 100, y: 0, width: 100, height: 50))
    return ctx.makeImage()!
}

/// 读取 CGImage 像素（x,y 左上原点）
func rgb(_ img: CGImage, _ x: Int, _ y: Int) -> (Int, Int, Int) {
    let rep = NSBitmapImageRep(cgImage: img)
    let c = rep.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
    return (Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
}
func rgb(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) -> (Int, Int, Int) {
    let c = rep.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
    return (Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
}
// 颜色空间转换会让数值略有偏差，这里按"主色"分类判断
func near(_ a: (Int, Int, Int), _ b: (Int, Int, Int), tol: Int = 8) -> Bool {
    func cls(_ c: (Int, Int, Int)) -> [Bool] { [c.0 > 150, c.1 > 150, c.2 > 150] }
    return cls(a) == cls(b) && max(abs(a.0 - b.0), abs(a.1 - b.1), abs(a.2 - b.2)) <= 60
}

MainActor.assumeIsolated {
    let image = makeImage()
    let screen = NSScreen.screens[0]
    let space = DisplaySpace(frameCG: CGRect(x: 0, y: 0, width: 100, height: 50), imagePixelWidth: image.width)
    let capture = DisplayCapture(displayID: 1, space: space, image: image, screen: screen)
    let renderer = AnnotationRenderer(capture: capture)

    // 1. 导出方向与像素尺寸
    let tl = ImageExporter.render(capture: capture, selection: CGRect(x: 0, y: 0, width: 50, height: 25), annotations: [], renderer: renderer)!
    check(tl.width == 100 && tl.height == 50, "export pixel size 100x50 (got \(tl.width)x\(tl.height))")
    check(near(rgb(tl, 5, 5), (255, 0, 0)) && near(rgb(tl, 95, 45), (255, 0, 0)), "export top-left quadrant is red \(rgb(tl, 5, 5))")
    let br = ImageExporter.render(capture: capture, selection: CGRect(x: 50, y: 25, width: 50, height: 25), annotations: [], renderer: renderer)!
    check(near(rgb(br, 10, 10), (255, 255, 255)), "export bottom-right quadrant is white \(rgb(br, 10, 10))")
    let straddle = ImageExporter.render(capture: capture, selection: CGRect(x: 40, y: 20, width: 20, height: 10), annotations: [], renderer: renderer)!
    check(near(rgb(straddle, 2, 2), (255, 0, 0)) && near(rgb(straddle, 38, 2), (0, 255, 0))
          && near(rgb(straddle, 2, 18), (0, 0, 255)) && near(rgb(straddle, 38, 18), (255, 255, 255)),
          "export straddling selection keeps quadrant layout")

    // 2. 标注：矩形位于选区局部左上
    let rectAnno = Annotation(shape: .rectangle(CGRect(x: 55, y: 30, width: 20, height: 10)), color: .black, width: 2)
    let withRect = ImageExporter.render(capture: capture, selection: CGRect(x: 50, y: 25, width: 50, height: 25), annotations: [rectAnno], renderer: renderer)!
    // 矩形左边线在本地 x=55 → 选区内 x=5pt → 10px；上边线 y=30 → 5pt → 10px
    check(near(rgb(withRect, 10, 20), (0, 0, 0)), "rect left edge at px(10,20) is black \(rgb(withRect, 10, 20))")
    check(near(rgb(withRect, 30, 10), (0, 0, 0)), "rect top edge at px(30,10) is black \(rgb(withRect, 30, 10))")
    check(near(rgb(withRect, 30, 20), (255, 255, 255)), "rect interior stays white")

    // 3. 文字：像素应落在 origin 下方（y 向下）而不是被翻转到上方
    let textAnno = Annotation(shape: .text("HH", origin: CGPoint(x: 5, y: 10), fontSize: 20, size: CGSize(width: 30, height: 24)), color: .black, width: 0)
    let bigSpace = DisplaySpace(frameCG: CGRect(x: 0, y: 0, width: 100, height: 50), imagePixelWidth: 200)
    let whiteImg: CGImage = {
        let ctx = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(.white); ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 100)); return ctx.makeImage()!
    }()
    let wcap = DisplayCapture(displayID: 1, space: bigSpace, image: whiteImg, screen: screen)
    let textOut = ImageExporter.render(capture: wcap, selection: CGRect(x: 0, y: 0, width: 100, height: 50), annotations: [textAnno], renderer: AnnotationRenderer(capture: wcap))!
    var minY = Int.max, maxY = -1, minX = Int.max
    for y in 0..<textOut.height { for x in 0..<textOut.width where rgb(textOut, x, y).0 < 128 { minY = min(minY, y); maxY = max(maxY, y); minX = min(minX, x) } }
    check(minY >= 20 && maxY <= 20 + 48 && minX >= 10, "text pixels inside expected box (y \(minY)...\(maxY), minX \(minX))")

    // 4. 马赛克：上半红区域打码后仍为红，不应出现下半的蓝色（方向正确）
    let mos = Annotation(shape: .mosaic([CGPoint(x: 10, y: 10), CGPoint(x: 30, y: 10)]), color: .red, width: 14)
    let mosOut = ImageExporter.render(capture: capture, selection: CGRect(x: 0, y: 0, width: 50, height: 25), annotations: [mos], renderer: renderer)!
    check(near(rgb(mosOut, 40, 20), (255, 0, 0), tol: 20), "mosaic over red area stays red \(rgb(mosOut, 40, 20))")

    // 5. PNG 编码
    let png = ImageExporter.pngData(tl, pixelScale: 2)
    check((png?.count ?? 0) > 0, "png encode ok (\(png?.count ?? 0) bytes)")
    if let png, let src = CGImageSourceCreateWithData(png as CFData, nil),
       let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
        check((props[kCGImagePropertyDPIWidth] as? Double) == 144, "png dpi 144 (\(props[kCGImagePropertyDPIWidth] ?? "nil"))")
    }

    // 6. 冻结背景视图（flipped + layer）方向
    let frozen = FrozenImageView(frame: NSRect(x: 0, y: 0, width: 100, height: 50), image: image, scale: 2)
    let rep = frozen.bitmapImageRepForCachingDisplay(in: frozen.bounds)!
    frozen.cacheDisplay(in: frozen.bounds, to: rep)
    check(near(rgb(rep, 2, 2), (255, 0, 0)) && near(rgb(rep, rep.pixelsWide - 3, rep.pixelsHigh - 3), (255, 255, 255)),
          "FrozenImageView top-left red / bottom-right white (rep \(rep.pixelsWide)x\(rep.pixelsHigh)) \(rgb(rep, 2, 2)) \(rgb(rep, rep.pixelsWide - 3, rep.pixelsHigh - 3))")

    // 7. OverlayView：编辑态选区内不变暗、选区外变暗；工具栏在选区附近
    let big = DisplaySpace(frameCG: CGRect(x: 0, y: 0, width: 800, height: 600), pixelScale: 1)
    let bigImg: CGImage = {
        let ctx = CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(.white); ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 590, width: 10, height: 10)) // 左上角 10x10 红
        return ctx.makeImage()!
    }()
    let bcap = DisplayCapture(displayID: 1, space: big, image: bigImg, screen: screen)
    let container = FlippedView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    let fv = FrozenImageView(frame: container.bounds, image: bigImg, scale: 1)
    container.addSubview(fv)
    let ov = OverlayView(frame: container.bounds, capture: bcap, windowRects: [CGRect(x: 100, y: 100, width: 300, height: 200)])
    container.addSubview(ov)
    ov.enterEditing(selection: CGRect(x: 200, y: 150, width: 200, height: 100))
    let orep = container.bitmapImageRepForCachingDisplay(in: container.bounds)!
    container.cacheDisplay(in: container.bounds, to: orep)
    let s = orep.pixelsWide / 800
    check(near(rgb(orep, 300 * s, 200 * s), (255, 255, 255)), "overlay: inside selection not dimmed \(rgb(orep, 300 * s, 200 * s))")
    let outside = rgb(orep, 50 * s, 500 * s)
    check(outside.0 < 200 && outside.0 > 80, "overlay: outside selection dimmed \(outside)")
    if let tb = ov.toolbar {
        check(tb.frame.minY == 258 && (abs(tb.frame.maxX - 400) < 1 || tb.frame.width > 396), "toolbar below selection (right aligned or clamped when wider) \(tb.frame)")
    } else { check(false, "toolbar exists") }
    // 选区编辑时工具栏像素应出现在 y≈260+ 处（深色背景）
    let tbPix = rgb(orep, 390 * s, 275 * s)
    check(tbPix.0 < 60, "toolbar drawn below selection at (390,275) \(tbPix)")

    // 8. 选择态：悬停高亮窗口 + 放大镜读取左上角红色像素
    let ov2 = OverlayView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), capture: bcap, windowRects: [CGRect(x: 100, y: 100, width: 300, height: 200)])
    let c2 = FlippedView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    c2.addSubview(FrozenImageView(frame: c2.bounds, image: bigImg, scale: 1))
    c2.addSubview(ov2)
    ov2.beginSelecting(pointer: CGPoint(x: 5, y: 5))
    check(ov2.hoverRect == CGRect(x: 0, y: 0, width: 800, height: 600), "hover falls back to whole display outside windows")
    ov2.beginSelecting(pointer: CGPoint(x: 150, y: 150))
    check(ov2.hoverRect == CGRect(x: 100, y: 100, width: 300, height: 200), "hover picks window under cursor")
    ov2.beginSelecting(pointer: CGPoint(x: 5, y: 5))
    ov2.hoverRect = CGRect(x: 0, y: 0, width: 800, height: 600)
    let r2 = c2.bitmapImageRepForCachingDisplay(in: c2.bounds)!
    c2.cacheDisplay(in: c2.bounds, to: r2)
    // 放大镜在光标右下 (25,25) 起，中心格子为像素 (5,5)（红色）；格子 8pt，中心格左上 = 25+8*8, 25+6*8
    let loupeCenter = rgb(r2, (25 + 8 * 8 + 4) * s, (25 + 6 * 8 + 1) * s)
    check(near(loupeCenter, (255, 0, 0)), "loupe center cell shows red pixel \(loupeCenter)")
    let loupeFar = rgb(r2, (25 + 16 * 8 + 4) * s, (25 + 12 * 8 + 4) * s)
    check(loupeFar.1 > 150, "loupe bottom-right cell shows white pixel (not red) \(loupeFar)")
}

// 9. 交互状态机（离屏窗口，不显示）
MainActor.assumeIsolated {
    _ = NSApplication.shared
    let screen = NSScreen.screens[0]
    let img: CGImage = {
        let ctx = CGContext(data: nil, width: 1600, height: 1200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(.white); ctx.fill(CGRect(x: 0, y: 0, width: 1600, height: 1200)); return ctx.makeImage()!
    }()
    let cap = DisplayCapture(displayID: 1, space: DisplaySpace(frameCG: CGRect(x: 0, y: 0, width: 800, height: 600), imagePixelWidth: 1600), image: img, screen: screen)
    let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: true)
    let container = FlippedView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    win.contentView = container
    let v = OverlayView(frame: container.bounds, capture: cap, windowRects: [CGRect(x: 100, y: 100, width: 300, height: 200)])
    container.addSubview(v)

    // 视图本地（y 向下）→ 窗口坐标（y 向上）
    func ev(_ type: NSEvent.EventType, _ p: CGPoint, clicks: Int = 1, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: p.x, y: 600 - p.y), modifierFlags: flags, timestamp: 0,
                           windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
    }
    func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], chars: String = "") -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: win.windowNumber,
                         context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }
    check(v.convert(NSPoint(x: 10, y: 590), from: nil) == CGPoint(x: 10, y: 10), "window→view conversion flips y")

    // 单击窗口 → 选中窗口矩形
    v.mouseMoved(with: ev(.mouseMoved, CGPoint(x: 150, y: 150)))
    v.mouseDown(with: ev(.leftMouseDown, CGPoint(x: 150, y: 150)))
    v.mouseUp(with: ev(.leftMouseUp, CGPoint(x: 151, y: 151)))
    check(v.phase == .editing && v.selection == CGRect(x: 100, y: 100, width: 300, height: 200), "click selects hovered window \(v.selection)")

    // 右键回到选择
    v.rightMouseDown(with: ev(.rightMouseDown, CGPoint(x: 150, y: 150)))
    check(v.phase == .selecting && v.toolbar == nil, "right-click after selection returns to selecting")

    // 拖拽自由选区（越界被裁剪）
    v.mouseDown(with: ev(.leftMouseDown, CGPoint(x: 500, y: 400)))
    v.mouseDragged(with: ev(.leftMouseDragged, CGPoint(x: 520, y: 420)))
    v.mouseDragged(with: ev(.leftMouseDragged, CGPoint(x: 900.3, y: 700)))
    v.mouseUp(with: ev(.leftMouseUp, CGPoint(x: 900.3, y: 700)))
    check(v.phase == .editing && v.selection == CGRect(x: 500, y: 400, width: 300, height: 200), "drag creates clamped selection \(v.selection)")

    // 拖动 bottomRight 手柄越过左上角 → 规范化
    v.mouseDown(with: ev(.leftMouseDown, CGPoint(x: 800, y: 600)))
    v.mouseDragged(with: ev(.leftMouseDragged, CGPoint(x: 450, y: 350)))
    v.mouseUp(with: ev(.leftMouseUp, CGPoint(x: 450, y: 350)))
    check(v.selection == CGRect(x: 450, y: 350, width: 50, height: 50), "resize handle crossing normalizes \(v.selection)")

    // 拖动选区内部移动
    v.mouseDown(with: ev(.leftMouseDown, CGPoint(x: 470, y: 370)))
    v.mouseDragged(with: ev(.leftMouseDragged, CGPoint(x: 370, y: 270)))
    v.mouseUp(with: ev(.leftMouseUp, CGPoint(x: 370, y: 270)))
    check(v.selection == CGRect(x: 350, y: 250, width: 50, height: 50), "move selection \(v.selection)")

    // 方向键：1 像素 = 0.5 点；⇧ = 10 像素
    _ = v.handleEditingKey(key(124))
    check(v.selection.minX == 350.5, "right arrow nudges 1px (0.5pt) \(v.selection.minX)")
    _ = v.handleEditingKey(key(125, .shift))
    check(v.selection.minY == 255, "shift+down nudges 10px (5pt) \(v.selection.minY)")

    // 选区放大后画矩形
    v.enterEditing(selection: CGRect(x: 100, y: 100, width: 400, height: 300))
    v.handleToolbar(.tool(.rectangle))
    v.handleToolbar(.color(.blue))
    v.mouseDown(with: ev(.leftMouseDown, CGPoint(x: 150, y: 150)))
    v.mouseDragged(with: ev(.leftMouseDragged, CGPoint(x: 250, y: 200)))
    v.mouseUp(with: ev(.leftMouseUp, CGPoint(x: 250, y: 200)))
    check(v.history.items.count == 1 && v.history.items[0].shape == .rectangle(CGRect(x: 150, y: 150, width: 100, height: 50)) && v.history.items[0].color == .blue,
          "rectangle tool creates annotation")

    // 在边框上拖动 → 移动该矩形（一次撤销步骤）
    v.mouseDown(with: ev(.leftMouseDown, CGPoint(x: 150, y: 175)))
    v.mouseDragged(with: ev(.leftMouseDragged, CGPoint(x: 160, y: 185)))
    v.mouseUp(with: ev(.leftMouseUp, CGPoint(x: 160, y: 185)))
    check(v.history.items.count == 1 && v.history.items[0].shape == .rectangle(CGRect(x: 160, y: 160, width: 100, height: 50)), "drag existing rect moves it")
    v.undo()
    check(v.history.items.first?.shape == .rectangle(CGRect(x: 150, y: 150, width: 100, height: 50)), "undo restores position")
    v.redo()
    check(v.history.items.first?.shape == .rectangle(CGRect(x: 160, y: 160, width: 100, height: 50)), "redo re-applies move")

    // ⌘Z / ⌘⇧Z 快捷键
    check(v.performKeyEquivalent(with: key(6, .command, chars: "z")) && v.history.items.first?.shape == .rectangle(CGRect(x: 150, y: 150, width: 100, height: 50)), "cmd+z undo")
    check(v.performKeyEquivalent(with: key(6, [.command, .shift], chars: "Z")) && v.history.items.first?.shape == .rectangle(CGRect(x: 160, y: 160, width: 100, height: 50)), "cmd+shift+z redo")

    // 序号自增
    v.handleToolbar(.tool(.number))
    v.mouseDown(with: ev(.leftMouseDown, CGPoint(x: 300, y: 300))); v.mouseUp(with: ev(.leftMouseUp, CGPoint(x: 300, y: 300)))
    v.mouseDown(with: ev(.leftMouseDown, CGPoint(x: 350, y: 300))); v.mouseUp(with: ev(.leftMouseUp, CGPoint(x: 350, y: 300)))
    let numbers = v.history.items.compactMap { if case .number(let n, _, _) = $0.shape { return n } else { return nil } }
    check(numbers == [1, 2], "number tool auto-increments \(numbers)")

    // 箭头 / 画笔 / 马赛克
    v.handleToolbar(.tool(.arrow))
    v.mouseDown(with: ev(.leftMouseDown, CGPoint(x: 120, y: 350))); v.mouseDragged(with: ev(.leftMouseDragged, CGPoint(x: 200, y: 380))); v.mouseUp(with: ev(.leftMouseUp, CGPoint(x: 200, y: 380)))
    v.handleToolbar(.tool(.pen))
    v.mouseDown(with: ev(.leftMouseDown, CGPoint(x: 400, y: 120))); v.mouseDragged(with: ev(.leftMouseDragged, CGPoint(x: 410, y: 130))); v.mouseDragged(with: ev(.leftMouseDragged, CGPoint(x: 420, y: 125))); v.mouseUp(with: ev(.leftMouseUp, CGPoint(x: 420, y: 125)))
    v.handleToolbar(.tool(.mosaic))
    v.mouseDown(with: ev(.leftMouseDown, CGPoint(x: 400, y: 300))); v.mouseDragged(with: ev(.leftMouseDragged, CGPoint(x: 450, y: 300))); v.mouseUp(with: ev(.leftMouseUp, CGPoint(x: 450, y: 300)))
    check(v.history.items.map(\.tool) == [.rectangle, .number, .number, .arrow, .pen, .mosaic], "arrow/pen/mosaic added \(v.history.items.map(\.tool))")

    // 文字：点击放置编辑框 → 输入 → 点击别处提交
    v.handleToolbar(.tool(.text))
    v.mouseDown(with: ev(.leftMouseDown, CGPoint(x: 200, y: 250)))
    check(v.textEditor != nil, "text tool opens inline editor")
    v.textEditor?.insertText("你好 Claude", replacementRange: NSRange(location: NSNotFound, length: 0))
    v.mouseDown(with: ev(.leftMouseDown, CGPoint(x: 450, y: 380)))
    v.mouseUp(with: ev(.leftMouseUp, CGPoint(x: 450, y: 380)))
    if case .text(let str, _, _, let size)? = v.history.items.last?.shape {
        check(str == "你好 Claude" && size.width > 20 && size.height > 10, "text committed with measured size \(size)")
    } else { check(false, "text committed") }
    check(v.textEditor == nil, "editor removed after commit")

    // 空文字不产生标注
    let countBefore = v.history.items.count
    v.mouseDown(with: ev(.leftMouseDown, CGPoint(x: 300, y: 150)))
    v.commitText()
    check(v.history.items.count == countBefore, "empty text is discarded")

    // 导出包含所有标注且尺寸正确（选区 400x300 点 @2x）
    let out = v.renderOutput()
    check(out?.width == 800 && out?.height == 600, "export size 800x600 px (\(out?.width ?? 0)x\(out?.height ?? 0))")

    // 双击选区（无工具）不会崩溃（controller 为 nil 时 output 为空操作）
    v.handleToolbar(.tool(.text)) // 再点一次取消工具
    check(v.tool == nil, "clicking active tool toggles it off")
}

// 10. 剪贴板：读写（使用独立命名的剪贴板，不会碰用户的系统剪贴板）
MainActor.assumeIsolated {
    let named = NSPasteboard(name: NSPasteboard.Name("soket-render-check-\(UUID().uuidString)"))
    defer { named.releaseGlobally() }
    let sys = SystemPasteboard(named)

    named.clearContents()
    named.setString("第一行\n  第二行", forType: .string)
    if case .content(.text(let t)) = PasteboardReader.read(named) {
        check(t == "第一行\n  第二行", "reader: plain text")
    } else { check(false, "reader: plain text") }

    // 敏感标记检测依赖 allTypes
    named.clearContents()
    let secret = NSPasteboardItem()
    secret.setString("hunter2", forType: .string)
    secret.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    named.writeObjects([secret])
    check(ClipboardPolicy.skipReason(types: sys.allTypes, frontmostBundleID: nil, isPaused: false) == .sensitiveMarker("org.nspasteboard.ConcealedType"),
          "concealed type detected from real NSPasteboard types")

    // 图片：TIFF → PNG
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 30, pixelsHigh: 20, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    named.clearContents()
    named.setData(rep.tiffRepresentation!, forType: .tiff)
    if case .content(.image(let png, let w, let h)) = PasteboardReader.read(named) {
        check(w == 30 && h == 20 && png.starts(with: [0x89, 0x50, 0x4E, 0x47]), "reader: tiff converted to png 30x20")
        let thumb = PasteboardReader.thumbnailPNG(from: png, maxPixels: 10)
        check(thumb.flatMap { NSBitmapImageRep(data: $0) }.map { max($0.pixelsWide, $0.pixelsHigh) } == 10, "thumbnail max side 10px")
    } else { check(false, "reader: image") }

    // 文件：只取路径；文件优先于文本
    named.clearContents()
    named.writeObjects([URL(fileURLWithPath: "/etc/hosts") as NSURL, URL(fileURLWithPath: "/tmp") as NSURL])
    if case .content(.files(let paths)) = PasteboardReader.read(named) {
        check(paths == ["/etc/hosts", "/tmp"], "reader: file urls → paths \(paths)")
    } else { check(false, "reader: files") }

    // 快照 / 恢复：多项、多类型、类型顺序
    named.clearContents()
    let i1 = NSPasteboardItem()
    i1.setString("<b>富文本</b>", forType: .html)
    i1.setString("富文本", forType: .string)
    let i2 = NSPasteboardItem()
    i2.setData(Data([1, 2, 3]), forType: NSPasteboard.PasteboardType("com.example.custom"))
    named.writeObjects([i1, i2])
    let before = sys.snapshot()
    check(before.items.count == 2 && before.items[0].data(forType: "public.html") != nil, "snapshot captures all items/types \(before.allTypes)")
    let session = TemporaryPasteSession(pasteboard: sys)
    session.writeTemporary(PasteboardReader.pasteboardContent(for: ClipboardItem.text("临时").item, fullText: "临时", png: nil)!)
    check(named.string(forType: .string) == "临时", "temporary write visible")
    check(session.restoreIfUnchanged() != nil, "restore performed")
    let after = sys.snapshot()
    check(after == before, "restored pasteboard equals original snapshot")
    check(named.string(forType: .html) == "<b>富文本</b>" && named.pasteboardItems?.count == 2, "restored html + custom item")

    // 历史条目写回：文件条目可被重新读成文件
    let filesItem = ClipboardItem.files(["/etc/hosts"])
    sys.write(PasteboardReader.pasteboardContent(for: filesItem, fullText: nil, png: nil)!)
    if case .content(.files(let paths)) = PasteboardReader.read(named) {
        check(paths == ["/etc/hosts"], "files item round-trips through pasteboard")
    } else { check(false, "files item round-trip") }
}

// 11. 剪贴板历史选择器（离屏，不显示面板）
@MainActor final class FakeClipboardSource: ClipboardPickerDataSource {
    var items: [ClipboardItem]
    var paused = false
    var actions: [(ClipboardPickerAction, String)] = []
    init(items: [ClipboardItem]) { self.items = items }
    var pickerItems: [ClipboardItem] { items }
    var isRecordingPaused: Bool { paused }
    var storageSummary: String { ClipboardUsage(items: items).summary }
    var ocrEnabled = true
    var pendingOCR: Set<UUID> = []
    var isOCREnabled: Bool { ocrEnabled }
    func isOCRPending(_ item: ClipboardItem) -> Bool { pendingOCR.contains(item.id) }
    func thumbnail(for item: ClipboardItem) -> NSImage? { item.kind == .image ? NSImage(size: NSSize(width: 10, height: 10)) : nil }
    func appIcon(bundleID: String?) -> NSImage? { nil }
    func picker(didChoose action: ClipboardPickerAction, item: ClipboardItem) {
        actions.append((action, item.previewText))
        switch action {
        case .togglePin: if let i = items.firstIndex(where: { $0.id == item.id }) { items[i].isPinned.toggle() }
        case .delete: items.removeAll { $0.id == item.id }
        default: break
        }
    }
}

MainActor.assumeIsolated {
    var list: [ClipboardItem] = []
    for (i, t) in ["最新 文本", "hello   world\n第二行", "第三条"].enumerated() {
        var it = ClipboardItem.text(t, source: ("com.apple.Safari", "Safari"), now: Date(timeIntervalSinceNow: -Double(i) * 120)).item
        it.updatedAt = it.createdAt
        list.append(it)
    }
    var pinned = ClipboardItem.text("固定的内容").item
    pinned.isPinned = true
    list.append(pinned)
    list.append(ClipboardItem.image(png: Data([1]), width: 64, height: 32))
    let source = FakeClipboardSource(items: list)
    let picker = ClipboardPickerController(dataSource: source)
    picker.panel.contentView?.layoutSubtreeIfNeeded()
    picker.reload(preservingSelection: false)

    func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], _ chars: String = "") -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: picker.panel.windowNumber,
                         context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }

    check(picker.tableView.numberOfRows == picker.model.rows.count && picker.model.rows.count == 7, "picker rows = 2 headers + 5 items (\(picker.tableView.numberOfRows))")
    check(picker.tableView.selectedRow == 1, "first selectable row (pinned) selected")
    let cell = picker.tableView.view(atColumn: 0, row: 1, makeIfNecessary: true) as? ClipboardItemCell
    check(cell?.titleLabel.stringValue == "固定的内容" && cell?.shortcutLabel.stringValue == "⌘1" && cell?.pinView.isHidden == false,
          "pinned row renders title/⌘1/pin (\(cell?.titleLabel.stringValue ?? "nil"))")
    let cell2 = picker.tableView.view(atColumn: 0, row: 4, makeIfNecessary: true) as? ClipboardItemCell
    check(cell2?.titleLabel.stringValue == "hello world 第二行" && cell2?.shortcutLabel.stringValue == "⌘3" && cell2?.metaLabel.stringValue.hasPrefix("Safari · ") == true,
          "recent row collapses whitespace, shows source + time (\(cell2?.metaLabel.stringValue ?? ""))")
    let imgCell = picker.tableView.view(atColumn: 0, row: 6, makeIfNecessary: true) as? ClipboardImageCell
    check(imgCell?.sizeLabel.stringValue == "64×32 · 1 B" && imgCell?.thumbView.image != nil && picker.tableView.rect(ofRow: 6).height >= 80,
          "image row: larger thumbnail row, pixel size + file size (\(imgCell?.sizeLabel.stringValue ?? "nil"))")
    let header = picker.tableView.view(atColumn: 0, row: 2, makeIfNecessary: true) as? ClipboardHeaderCell
    check(header?.label.stringValue == "最近", "section header 最近")

    check(picker.handleKey(key(125)) && picker.tableView.selectedRow == 3, "↓ skips header (row \(picker.tableView.selectedRow))")
    check(picker.handleKey(key(126)) && picker.tableView.selectedRow == 1, "↑ back to pinned")
    for _ in 0..<10 { _ = picker.handleKey(key(125)) }
    check(picker.tableView.selectedRow == 6, "↓ stops at last row")

    check(picker.handleKey(key(35, .command, "p")) && source.items.first(where: { $0.kind == .image })?.isPinned == true, "⌘P pins selected item")
    check(picker.selectedItem?.kind == .image, "selection follows item after pin/reload")
    check(picker.model.item(forShortcut: 1)?.kind == .image || picker.model.item(forShortcut: 2)?.kind == .image, "pinned image moved to pinned section")

    source.actions.removeAll()
    check(picker.handleKey(key(19, .command, "2")), "⌘2 handled")
    let expected2 = picker.model.item(forShortcut: 2)?.previewText
    check(source.actions.count == 1 && source.actions[0].0 == .paste && source.actions[0].1 == expected2, "⌘2 pastes item #2 (\(source.actions.map { $0.1 }))")

    picker.reload(preservingSelection: false)
    source.actions.removeAll()
    _ = picker.handleKey(key(36, .shift, "\r"))
    check(source.actions.first?.0 == .copy, "⇧↩ = copy only")
    _ = picker.handleKey(key(36, [], "\r"))
    check(source.actions.last?.0 == .paste, "↩ = paste")
    _ = picker.handleKey(key(8, .command, "c"))
    check(source.actions.last?.0 == .copy, "⌘C = copy only")

    picker.reload(preservingSelection: false)
    let countBefore = source.items.count
    _ = picker.handleKey(key(51, [], "\u{7f}"))
    check(source.items.count == countBefore - 1 && picker.tableView.selectedRow >= 0, "⌫ with empty search deletes and keeps a selection")
    picker.searchField.stringValue = "abc"
    check(!picker.handleKey(key(51, [], "\u{7f}")), "⌫ with search text is left to the field")
    check(picker.handleKey(key(51, .command, "\u{7f}")) && source.items.count == countBefore - 2, "⌘⌫ deletes even with search text")

    picker.searchField.stringValue = "zzzz"
    picker.reload(preservingSelection: false)
    check(!picker.emptyLabel.isHidden && picker.emptyLabel.stringValue == "没有匹配的内容", "empty state: no match")
    picker.searchField.stringValue = "第三"
    picker.reload(preservingSelection: false)
    check(picker.model.itemCount == 1 && picker.tableView.selectedRow == 0 && picker.emptyLabel.isHidden, "search filters to one row")

    let empty = FakeClipboardSource(items: [])
    let p2 = ClipboardPickerController(dataSource: empty)
    p2.reload(preservingSelection: false)
    check(p2.emptyLabel.stringValue == "还没有剪贴板记录" && !p2.emptyLabel.isHidden, "empty state: no records")
    empty.paused = true
    p2.reload(preservingSelection: false)
    check(p2.emptyLabel.stringValue == "记录已暂停", "empty state: paused")
    source.paused = true
    picker.searchField.stringValue = ""
    picker.reload(preservingSelection: false)
    check(picker.usageLabel.stringValue.hasSuffix("记录已暂停") && picker.usageLabel.stringValue.hasPrefix("共 "), "usage footer shows count + paused (\(picker.usageLabel.stringValue))")

    check(picker.handleKey(key(53)) && !picker.isVisible, "Esc closes")

    // 面板内容可离屏绘制
    if let content = picker.panel.contentView, let r = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
        content.cacheDisplay(in: content.bounds, to: r)
        check(r.pixelsWide > 0 && content.frame.size == ClipboardPickerController.panelSize, "picker content renders offscreen \(content.frame.size)")
    }

    // 设置窗口按标签页调整高度："通用"页很矮；"截图"页放得下 4 个快捷键行（没有剪贴板时剪贴板快捷键也在这页）
    let settings = SettingsWindowController()
    let generalSize = settings.window?.contentView?.frame.size ?? .zero
    settings.selectedTab = 1
    let size = settings.window?.contentView?.frame.size ?? .zero
    check(size.width >= 480 && size.height > 200 && size.height > generalSize.height,
          "settings: screenshot tab fits 4 hotkey rows \(size), general tab \(generalSize)")
}

// 12. 选择器：类型筛选、图片行识别文字、⌥↩ / 右键菜单中的识别文字操作
MainActor.assumeIsolated {
    var withText = ClipboardItem.image(png: Data([1, 2]), width: 1512, height: 982)
    withText.byteCount = 1_234_567
    withText.ocrText = "订单号 20260914\nHello"
    withText.ocrStatus = .done
    let pending = ClipboardItem.image(png: Data([3]), width: 100, height: 100)
    var noText = ClipboardItem.image(png: Data([4]), width: 50, height: 400)
    noText.ocrStatus = .noText
    let txt = ClipboardItem.text("普通文字").item
    let file = ClipboardItem.files(["/etc/hosts"])
    let source = FakeClipboardSource(items: [withText, pending, noText, txt, file])
    source.pendingOCR = [pending.id]
    let picker = ClipboardPickerController(dataSource: source)
    picker.reload(preservingSelection: false)

    func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], _ chars: String = "") -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: picker.panel.windowNumber,
                         context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }

    check(picker.filter == .all && picker.model.itemCount == 5, "filter starts at 全部")
    check(picker.usageLabel.stringValue == "共 5 条 · 图片 1.2 MB", "picker footer usage (\(picker.usageLabel.stringValue))")
    let c0 = picker.tableView.view(atColumn: 0, row: 0, makeIfNecessary: true) as? ClipboardImageCell
    check(c0?.ocrLabel.stringValue == "订单号 20260914" && c0?.ocrLabel.isHidden == false && c0?.sizeLabel.stringValue == "1512×982 · 1.2 MB",
          "image row shows OCR first line + size (\(c0?.ocrLabel.stringValue ?? "nil") | \(c0?.sizeLabel.stringValue ?? ""))")
    let c1 = picker.tableView.view(atColumn: 0, row: 1, makeIfNecessary: true) as? ClipboardImageCell
    check(c1?.ocrLabel.stringValue == "识别中…", "pending OCR shows 识别中…")
    let c2 = picker.tableView.view(atColumn: 0, row: 2, makeIfNecessary: true) as? ClipboardImageCell
    check(c2?.ocrLabel.isHidden == true, "no OCR text → nothing shown")

    _ = picker.handleKey(key(48, [], "\t"))
    check(picker.filter == .text && picker.filterControl.selectedSegment == 1 && picker.model.itemCount == 1, "Tab → 文字")
    _ = picker.handleKey(key(124, .command))
    check(picker.filter == .image && picker.model.itemCount == 3, "⌘→ → 图片")
    _ = picker.handleKey(key(123, .command))
    _ = picker.handleKey(key(123, .command))
    check(picker.filter == .all, "⌘← ⌘← back to 全部")
    _ = picker.handleKey(key(48, .shift, "\t"))
    check(picker.filter == .files && picker.model.itemCount == 1, "⇧Tab wraps to 文件")
    picker.setFilter(.image)
    picker.searchField.stringValue = "20260914"
    picker.reload(preservingSelection: false)
    check(picker.model.itemCount == 1 && picker.selectedItem?.id == withText.id, "filter + search on OCR text combine")

    source.actions.removeAll()
    _ = picker.handleKey(key(36, .option, "\r"))
    check(source.actions.count == 1 && source.actions[0].0 == .pasteOCRText, "⌥↩ pastes recognized text")

    picker.searchField.stringValue = ""
    picker.setFilter(.all)
    let noTextRow = picker.model.row(of: noText.id)!
    picker.select(row: noTextRow)
    source.actions.removeAll()
    _ = picker.handleKey(key(36, .option, "\r"))
    check(source.actions.isEmpty, "⌥↩ on image without text does nothing")

    let menu = NSMenu()
    picker.buildContextMenu(menu, row: picker.model.row(of: withText.id)!)
    let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
    check(titles == ["粘贴图片", "仅复制", "粘贴识别的文字", "复制识别的文字", "固定", "删除"], "context menu with OCR actions \(titles)")
    picker.buildContextMenu(menu, row: noTextRow)
    check(!menu.items.contains { $0.title.contains("识别") }, "no OCR menu items without text")

    // 关闭文字识别：不显示识别相关 UI
    source.ocrEnabled = false
    picker.reload(preservingSelection: false)
    let off0 = picker.tableView.view(atColumn: 0, row: picker.model.row(of: withText.id)!, makeIfNecessary: true) as? ClipboardImageCell
    let off1 = picker.tableView.view(atColumn: 0, row: picker.model.row(of: pending.id)!, makeIfNecessary: true) as? ClipboardImageCell
    check(off0?.ocrLabel.isHidden == true && off1?.ocrLabel.isHidden == true && !picker.footerLabel.stringValue.contains("⌥↩"), "OCR off hides OCR UI")
    picker.buildContextMenu(menu, row: picker.model.row(of: withText.id)!)
    check(!menu.items.contains { $0.title.contains("识别") }, "OCR off hides OCR menu items")

    // 不真正显示面板，只验证"重新打开"时的状态重置：搜索清空、筛选保留
    picker.searchField.stringValue = "abc"
    picker.resetForShow()
    check(picker.filter == .all && picker.searchField.stringValue.isEmpty, "reopen clears search")
    picker.setFilter(.image)
    picker.resetForShow()
    check(picker.filter == .image && picker.filterControl.selectedSegment == 2, "filter remembered within session")
}

// 13. 设置窗口的剪贴板区域
MainActor.assumeIsolated {
    let coordinator = ClipboardCoordinator()   // 未调用 start()：不访问钥匙串、不轮询剪贴板
    let settings = SettingsWindowController(clipboard: coordinator)
    settings.refreshClipboard()
    settings.selectedTab = 3   // 通用、截图、翻译、剪贴板
    let size = settings.window?.contentView?.frame.size ?? .zero
    check(settings.agePopup.titleOfSelectedItem == "30 天" && settings.countPopup.titleOfSelectedItem == "500 条"
          && settings.imageSpacePopup.titleOfSelectedItem == "500 MB",
          "settings: retention defaults (\(settings.agePopup.titleOfSelectedItem ?? ""), \(settings.countPopup.titleOfSelectedItem ?? ""), \(settings.imageSpacePopup.titleOfSelectedItem ?? ""))")
    check(settings.agePopup.itemTitles == ["7 天", "30 天", "90 天", "永久"] && settings.imageSpacePopup.itemTitles == ["200 MB", "500 MB", "1 GB"],
          "settings: popup options")
    check(settings.usageLabel.stringValue == "共 0 条 · 图片 0 MB" && settings.ocrCheckbox.state == .on, "settings: usage + OCR default on")
    // 窗口高度跟着这一页的内容走：最底下的控件也必须完整地在窗口里（没有被裁掉）
    let content = settings.window?.contentView
    content?.layoutSubtreeIfNeeded()
    let controls: [NSView] = [settings.agePopup, settings.countPopup, settings.imageSpacePopup, settings.usageLabel, settings.ocrCheckbox]
    let clipped = controls.filter { v in
        guard let content, v.window != nil else { return true }
        return !content.bounds.contains(v.convert(v.bounds, to: content))
    }
    check(size.width >= 480 && size.height > 300 && clipped.isEmpty,
          "settings: clipboard tab shows all retention controls \(size), clipped \(clipped.count)")
}

// 14. 真实的 Vision 文字识别（中文 + 英文）
do {
    let w = 1000, h = 220
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: w, height: h).fill()
    ("订单号 20260914 Hello" as NSString).draw(at: NSPoint(x: 40, y: 70), withAttributes: [
        .font: NSFont.systemFont(ofSize: 64, weight: .regular), .foregroundColor: NSColor.black,
    ])
    NSGraphicsContext.restoreGraphicsState()
    let png = rep.representation(using: .png, properties: [:])!
    let start = Date()
    do {
        let text = try ClipboardOCRService.recognizeText(inImageData: png)
        let elapsed = Date().timeIntervalSince(start)
        let hasChinese = ["订", "单", "号"].contains { text.contains($0) }
        check(text.contains("20260914") && text.contains("Hello") && hasChinese,
              "Vision OCR recognized zh+en: \"\(text)\" (\(String(format: "%.2f", elapsed))s)")
    } catch {
        check(false, "Vision OCR threw: \(error)")
    }

    // 后台队列：完成回调在主线程；取消后排队中的任务作废
    let service = ClipboardOCRService()
    final class Box: @unchecked Sendable { var outcomes: [String] = []; var done = 0 }
    let box = Box()
    for tag in ["first", "second"] {
        service.enqueue(loadPNG: { png }, completion: { outcome in
            switch outcome {
            case .text(let t): box.outcomes.append("\(tag):text:\(t.contains("Hello"))")
            case .failed: box.outcomes.append("\(tag):failed")
            case .cancelled: box.outcomes.append("\(tag):cancelled")
            }
            box.done += 1
        })
    }
    service.cancelPending()
    service.enqueue(loadPNG: { nil }, completion: { outcome in
        if case .failed = outcome { box.outcomes.append("third:failed") } else { box.outcomes.append("third:other") }
        box.done += 1
    })
    let deadline = Date().addingTimeInterval(60)
    while box.done < 3 && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    check(box.outcomes.contains("second:cancelled") && box.outcomes.contains("third:failed") && box.outcomes.count == 3,
          "OCR queue: cancel drops queued job, missing data → failed \(box.outcomes)")
}
print(failures == 0 ? "ALL PASS" : "\(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
