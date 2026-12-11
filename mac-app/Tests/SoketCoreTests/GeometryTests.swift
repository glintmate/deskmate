import CoreGraphics
import Testing
@testable import SoketCore

@Suite struct CoordinateTests {
    @Test func appKitToCGRoundTrip() {
        let primaryH: CGFloat = 982
        let p = CGPoint(x: 100, y: 900)
        let cg = ScreenCoordinates.cgPoint(fromAppKit: p, primaryHeight: primaryH)
        #expect(cg == CGPoint(x: 100, y: 82))
        #expect(ScreenCoordinates.appKitPoint(fromCG: cg, primaryHeight: primaryH) == p)
    }

    @Test func secondaryDisplayAboveAndLeft() {
        // 主屏 1512x982；副屏 1920x1080 放在主屏左上方（CG 坐标 x/y 为负）
        let primaryH: CGFloat = 982
        let secondaryCG = CGRect(x: -1920, y: -1080, width: 1920, height: 1080)
        let appKit = ScreenCoordinates.appKitRect(fromCG: secondaryCG, primaryHeight: primaryH)
        #expect(appKit == CGRect(x: -1920, y: 982, width: 1920, height: 1080))
        #expect(ScreenCoordinates.cgRect(fromAppKit: appKit, primaryHeight: primaryH) == secondaryCG)
    }

    @Test func windowRectToDisplayLocalAndPixels() {
        let space = DisplaySpace(frameCG: CGRect(x: 1512, y: 0, width: 1920, height: 1080), imagePixelWidth: 1920)
        #expect(space.pixelScale == 1)
        let win = CGRect(x: 1400, y: 100, width: 400, height: 300)  // 横跨两屏
        let local = space.localClipped(fromGlobalCG: win)
        #expect(local == CGRect(x: 0, y: 100, width: 288, height: 300))

        let retina = DisplaySpace(frameCG: CGRect(x: 0, y: 0, width: 1512, height: 982), imagePixelWidth: 3024)
        #expect(retina.pixelScale == 2)
        #expect(retina.pixelRect(fromLocal: CGRect(x: 10.25, y: 20, width: 100.5, height: 50)) ==
                CGRect(x: 21, y: 40, width: 201, height: 100))
        let (px, py) = retina.pixelPoint(fromLocal: CGPoint(x: 10.75, y: 3.2))
        #expect(px == 21 && py == 6)
        #expect(retina.snap(CGRect(x: 0.3, y: 0, width: 10, height: 10)).minX == 0.5)
        #expect(retina.localClipped(fromGlobalCG: CGRect(x: 2000, y: 0, width: 10, height: 10)) == nil)
    }

    @Test func displayLookup() {
        let spaces = [
            DisplaySpace(frameCG: CGRect(x: 0, y: 0, width: 1512, height: 982), pixelScale: 2),
            DisplaySpace(frameCG: CGRect(x: 1512, y: -200, width: 1920, height: 1080), pixelScale: 1),
        ]
        #expect(indexOfDisplay(containing: CGPoint(x: 1600, y: -100), in: spaces) == 1)
        #expect(indexOfDisplay(containing: CGPoint(x: 10, y: 10), in: spaces) == 0)
        #expect(indexOfDisplay(containing: CGPoint(x: 3432, y: 500), in: spaces) == 1)
        #expect(indexOfDisplay(bestMatching: CGRect(x: 1400, y: 0, width: 400, height: 100), in: spaces) == 1)
    }
}

@Suite struct SelectionGeometryTests {
    let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)

    @Test func resizeCrossingOppositeEdgeNormalizes() {
        let r = CGRect(x: 100, y: 100, width: 200, height: 100)
        let out = SelectionGeometry.resize(r, handle: .left, to: CGPoint(x: 400, y: 0), within: bounds)
        #expect(out == CGRect(x: 300, y: 100, width: 100, height: 100))
        let clamped = SelectionGeometry.resize(r, handle: .bottomRight, to: CGPoint(x: 2000, y: 2000), within: bounds)
        #expect(clamped == CGRect(x: 100, y: 100, width: 900, height: 700))
    }

    @Test func moveClampsInsideBounds() {
        let r = CGRect(x: 900, y: 700, width: 200, height: 50)
        let out = SelectionGeometry.move(CGRect(x: 10, y: 10, width: 200, height: 50), by: CGSize(width: 5000, height: -50), within: bounds)
        #expect(out == CGRect(x: 800, y: 0, width: 200, height: 50))
        _ = r
    }

    @Test func handleHitTest() {
        let r = CGRect(x: 100, y: 100, width: 200, height: 100)
        #expect(SelectionGeometry.handle(at: CGPoint(x: 103, y: 98), in: r) == .topLeft)
        #expect(SelectionGeometry.handle(at: CGPoint(x: 200, y: 201), in: r) == .bottom)
        #expect(SelectionGeometry.handle(at: CGPoint(x: 150, y: 150), in: r) == nil)
    }

    @Test func toolbarPlacement() {
        let size = CGSize(width: 300, height: 36)
        let below = SelectionGeometry.toolbarFrame(size: size, selection: CGRect(x: 400, y: 100, width: 400, height: 200), bounds: bounds)
        #expect(below.minY == 308 && below.maxX == 800)
        let above = SelectionGeometry.toolbarFrame(size: size, selection: CGRect(x: 400, y: 100, width: 400, height: 690), bounds: bounds)
        #expect(above.maxY == 92)
        let inside = SelectionGeometry.toolbarFrame(size: size, selection: bounds, bounds: bounds)
        #expect(bounds.contains(inside))
        let leftClamp = SelectionGeometry.toolbarFrame(size: size, selection: CGRect(x: 0, y: 0, width: 50, height: 50), bounds: bounds)
        #expect(leftClamp.minX == 4)
    }

    @Test func loupeFlipsAtEdges() {
        let size = CGSize(width: 120, height: 140)
        let normal = SelectionGeometry.loupeFrame(size: size, cursor: CGPoint(x: 100, y: 100), bounds: bounds)
        #expect(normal.origin == CGPoint(x: 120, y: 120))
        let corner = SelectionGeometry.loupeFrame(size: size, cursor: CGPoint(x: 990, y: 790), bounds: bounds)
        #expect(corner.maxX == 970 && corner.maxY == 770)
    }
}
