import Foundation
import Metal
@testable import MetalDroidCore
import Testing
@testable import MetalDroidRender

@Suite struct RenderTests {
    @Test func turnsPositionsBack() {
        let p = CGPoint(x: 0.2, y: 0.1)
        #expect(ViewportLayout.unturn(p, 0) == p)
        // On its side, the top left of the picture is the top right of the upright phone.
        #expect(ViewportLayout.unturn(.zero, 1) == CGPoint(x: 1, y: 0))
        #expect(ViewportLayout.unturn(.zero, 2) == CGPoint(x: 1, y: 1) && ViewportLayout.unturn(.zero, 3) == CGPoint(x: 0, y: 1))
    }
    @Test func layouts() {
        let g = CGSize(width: 100, height: 200)
        #expect(ViewportLayout.rect(guest: g, drawable: .init(width: 350, height: 500), mode: .pixelPerfect) == CGRect(x: 75, y: 50, width: 200, height: 400))
        #expect(ViewportLayout.rect(guest: g, drawable: .init(width: 350, height: 500), mode: .nativeHiDPI) == CGRect(x: 50, y: 0, width: 250, height: 500))
        #expect(ViewportLayout.rect(guest: g, drawable: .init(width: 90, height: 150), mode: .pixelPerfect).size == CGSize(width: 50, height: 100))
        #expect(ViewportLayout.rect(guest: g, drawable: .zero, mode: .nativeHiDPI) == .zero)
    }
    @Test func mapsPoints() {
        let r = CGRect(x: 50, y: 0, width: 100, height: 200)
        #expect(ViewportLayout.normalize(.init(x: 100, y: 50), in: r, clamp: false) == CGPoint(x: 0.5, y: 0.25))
        #expect(ViewportLayout.normalize(.init(x: 10, y: 50), in: r, clamp: false) == nil)
        #expect(ViewportLayout.normalize(.init(x: 10, y: 50), in: r, clamp: true)?.x == 0)
    }
    /// 2x2 guest: red, green / blue, white. Every mode must keep orientation, channel order and letterboxing.
    @Test(arguments: ScalingMode.allCases) func drawsPixels(_ mode: ScalingMode) throws {
        let r = try MetalRenderer(), fb = Framebuffer()
        fb.resize(2, 2)
        fb.update(.init(x: 0, y: 0, width: 2, height: 2), Data([0, 0, 255, 0, 0, 255, 0, 0, 255, 0, 0, 0, 255, 255, 255, 0]))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 96, height: 64, mipmapped: false)
        d.usage = [.renderTarget]; d.storageMode = .shared
        let t = try #require(r.device.makeTexture(descriptor: d))
        r.render(fb, to: t, mode: mode)
        func px(_ x: Int, _ y: Int) -> [UInt8] {
            var p = [UInt8](repeating: 0, count: 4)
            t.getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
            return p
        }
        #expect(px(18, 2) == [0, 0, 255, 255] && px(77, 2) == [0, 255, 0, 255])
        #expect(px(18, 61) == [255, 0, 0, 255] && px(77, 61) == [255, 255, 255, 255])
        #expect(px(4, 32) == [0, 0, 0, 255])
    }
    /// A still screen sends one frame, so a frame that couldn't be drawn has to be tried again.
    @Test func retriesFramesItCouldNotDraw() throws {
        let r = try MetalRenderer(), fb = Framebuffer()
        fb.resize(2, 2)
        var asked = 0
        for _ in 0..<2 { #expect(!r.draw(fb, to: { asked += 1; return nil }(), size: .init(width: 8, height: 8), mode: .nativeHiDPI, force: false)) }
        #expect(asked == 2)
    }
    /// The same picture through shared memory, in both channel orders and with a new frame each time.
    @Test func drawsSharedFrames() throws {
        let r = try MetalRenderer(), ring = try FrameRing(width: 4, height: 2), fb = Framebuffer(ring: ring)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 80, height: 40, mipmapped: false)
        d.usage = [.renderTarget]; d.storageMode = .shared
        let t = try #require(r.device.makeTexture(descriptor: d))
        for (rgba, pixel) in [(true, [255, 0, 0, 255]), (false, [0, 0, 255, 255]), (true, [255, 0, 0, 255]), (false, [0, 0, 255, 255])] as [(Bool, [UInt8])] {
            ring.publish(width: 4, height: 2, rgba: rgba, Data((0..<8).flatMap { _ in pixel }))
            r.render(fb, to: t, mode: .nativeHiDPI)
            var p = [UInt8](repeating: 0, count: 4)
            t.getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(40, 20, 1, 1), mipmapLevel: 0)
            #expect(p == [0, 0, 255, 255])
        }
        #expect(fb.size == (4, 2))
    }
}
