import AppKit
import Testing

@testable import JPScreenShot

@MainActor
@Suite("撮影範囲の選択")
struct CaptureSelectionTests {
    @Test("画面を固定するウィンドウは等倍でアニメーションせずに表示する")
    func instantOverlay() throws {
        let screen = try #require(NSScreen.screens.first)
        let overlay = OverlayWindow(screen: screen)
        defer { overlay.close() }
        #expect(overlay.animationBehavior == .none)
        #expect(overlay.frame == screen.frame)
        #expect(overlay.overlayView.backingScale == screen.backingScaleFactor)
    }

    @Test("非アクティブでも最初のクリックを受け取る")
    func acceptsFirstClick() {
        #expect(OverlayView().acceptsFirstMouse(for: nil))
    }

    @Test("左上の副画面でも静止画の左上から Retina ピクセルを数える")
    func secondaryRetinaScreen() {
        let frame = CGRect(x: -1200, y: 400, width: 1200, height: 800)
        let selection = CGRect(x: -1150, y: 1000, width: 200, height: 120)
        #expect(ScreenGeometry.pixelRect(selection, in: frame, scale: 2)
            == CGRect(x: 100, y: 160, width: 400, height: 240))
    }

    @Test("メニューが閉じた後も撮影開始時の画像の上部を切り抜ける")
    func frozenMenu() async throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try #require(CGContext(
            data: nil, width: 80, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let menu = CGRect(x: 10, y: 40, width: 30, height: 12)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(menu)
        let snapshot = ScreenCaptureService.Snapshot(
            source: try #require(context.makeImage()),
            frame: CGRect(x: 0, y: 0, width: 40, height: 30),
            scale: 2, maxEDR: 1, colorSpace: space)
        context.clear(menu)
        let result = try await snapshot.crop(CGRect(x: 5, y: 20, width: 15, height: 6))
        #expect(result.pixelSize == menu.size)
        #expect(!CaptureFallback.isFullyTransparent(result.image))
        let below = try await snapshot.crop(CGRect(x: 5, y: 4, width: 15, height: 6))
        #expect(CaptureFallback.isFullyTransparent(below.image))
    }

    @Test("画面をまたぐ場合は対象画面との交差部分を使う")
    func clipToScreen() {
        let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let selection = CGRect(x: -50, y: 400, width: 250, height: 250)
        #expect(ScreenGeometry.pixelRect(selection, in: frame, scale: 1)
            == CGRect(x: 0, y: 0, width: 200, height: 200))
        #expect(ScreenGeometry.pixelRect(selection.offsetBy(dx: 900, dy: 0),
                                         in: frame, scale: 1).isEmpty)
    }
}
