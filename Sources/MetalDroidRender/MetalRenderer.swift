import Metal
import MetalDroidCore
import QuartzCore
import simd

/// Uploads changed guest pixels and draws them into a CAMetalLayer drawable.
public final class MetalRenderer {
    // Compiled at launch so the package builds without Xcode's offline Metal toolchain.
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct V { float4 pos [[position]]; float2 uv; };
    struct U { float4 rect; float2 guest; float2 scale; uint mode; uint turns; };
    vertex V vs(uint id [[vertex_id]], constant U &u [[buffer(0)]]) {
        float2 c = float2(id & 1, id >> 1);
        V o;
        o.pos = float4(mix(u.rect.xy, u.rect.zw, c), 0, 1);
        o.uv = u.turns == 1 ? float2(1 - c.y, c.x) : u.turns == 2 ? 1 - c : u.turns == 3 ? float2(c.y, 1 - c.x) : c;
        return o;
    }
    fragment float4 fs(V in [[stage_in]], constant U &u [[buffer(0)]], texture2d<float> t [[texture(0)]]) {
        constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
        constexpr sampler linear(filter::linear, address::clamp_to_edge);
        float2 uv = in.uv;
        float3 c;
        if (u.scale.x < 1.0) {
            // Shrinking: average four samples across the output pixel so thin lines don't drop out.
            float2 d = 0.25 / (u.guest * u.scale);
            c = (t.sample(linear, uv + d).rgb + t.sample(linear, uv - d).rgb
               + t.sample(linear, uv + float2(d.x, -d.y)).rgb + t.sample(linear, uv + float2(-d.x, d.y)).rgb) * 0.25;
        } else if (u.mode == 0) {
            c = t.sample(nearest, uv).rgb;
        } else if (u.mode == 1) {
            // Blend only within half an output pixel of a texel edge.
            float2 p = uv * u.guest, f = fract(p) - 0.5, r = 0.5 - 0.5 / u.scale;
            float2 s = (f - clamp(f, -r, r)) * u.scale + 0.5;
            c = t.sample(linear, (floor(p) + s) / u.guest).rgb;
        } else {
            c = t.sample(linear, uv).rgb;
        }
        return float4(c, 1);
    }
    """
    private struct Uniforms { var rect: SIMD4<Float>, guest: SIMD2<Float>, scale: SIMD2<Float>, mode: UInt32, turns: UInt32 }

    public let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private var texture: MTLTexture?
    /// Metal's view of the shared frames, and a texture for each slot.
    private var shared: (ring: FrameRing, buffer: MTLBuffer)?
    private var slots: [Int: (frame: FrameRing.Frame, texture: MTLTexture)] = [:]
    private var shownSequence: UInt64 = 0
    /// A new frame was taken in but hasn't been presented yet.
    private var unshown = false
    /// Uploads write into a texture the GPU may still be reading, so only one frame is in flight.
    private let inFlight = DispatchSemaphore(value: 1)

    public init() throws {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { throw MDError("Metal isn't available") }
        device = d; queue = q
        let lib = try d.makeLibrary(source: Self.shader, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "vs")
        desc.fragmentFunction = lib.makeFunction(name: "fs")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try d.makeRenderPipelineState(descriptor: desc)
    }

    /// Returns true if any guest pixels changed.
    private func upload(_ fb: Framebuffer) -> Bool {
        if let ring = fb.ring { return adopt(ring, fb) }
        let (w, h) = fb.size
        guard w > 0, h > 0 else { return false }
        if texture?.width != w || texture?.height != h {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            d.usage = .shaderRead; d.storageMode = .shared
            texture = device.makeTexture(descriptor: d)
            fb.markAllDirty()
        }
        var changed = false
        fb.consumeDirty { base, stride, r in
            guard let t = texture, r.x + r.width <= t.width, r.y + r.height <= t.height else { return }
            t.replace(region: MTLRegionMake2D(r.x, r.y, r.width, r.height), mipmapLevel: 0,
                      withBytes: base + r.y * stride + r.x * 4, bytesPerRow: stride)
            changed = true
        }
        return changed
    }

    /// Points `texture` at the newest shared frame. Nothing is copied.
    private func adopt(_ ring: FrameRing, _ fb: Framebuffer) -> Bool {
        if shared?.ring !== ring {
            slots = [:]; texture = nil; shownSequence = 0
            // The closure keeps the memory mapped for as long as Metal can touch it.
            guard let b = device.makeBuffer(bytesNoCopy: ring.base, length: ring.byteCount, options: .storageModeShared,
                                            deallocator: { _, _ in withExtendedLifetime(ring) {} }) else { return false }
            shared = (ring, b)
        }
        guard let buffer = shared?.buffer, let f = ring.acquire(), f.sequence != shownSequence else { return false }
        if let s = slots[f.slot], s.frame.width == f.width, s.frame.height == f.height, s.frame.stride == f.stride, s.frame.rgba == f.rgba {
            texture = s.texture
        } else {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f.rgba ? .rgba8Unorm : .bgra8Unorm, width: f.width, height: f.height, mipmapped: false)
            d.usage = .shaderRead; d.storageMode = .shared
            guard f.stride % device.minimumLinearTextureAlignment(for: d.pixelFormat) == 0,
                  let t = buffer.makeTexture(descriptor: d, offset: f.offset, bytesPerRow: f.stride) else { return false }
            slots[f.slot] = (f, t); texture = t
            fb.noteSize(f.width, f.height)
        }
        shownSequence = f.sequence
        return true
    }

    /// Draws if there is something new or `force` is set. Returns whether it presented.
    public func draw(_ fb: Framebuffer, to drawable: @autoclosure () -> CAMetalDrawable?, size: CGSize,
                     mode: ScalingMode, turns: Int = 0, force: Bool) -> Bool {
        guard inFlight.wait(timeout: .now()) == .success else { return false }
        var submitted = false
        defer { if !submitted { inFlight.signal() } }
        if upload(fb) { unshown = true }
        guard unshown || force, let texture, let drawable = drawable(),
              let cb = encode(texture, to: drawable.texture, size: size, mode: mode, turns: turns) else { return false }
        cb.addCompletedHandler { [inFlight] _ in inFlight.signal() }
        cb.present(drawable)
        cb.commit()
        submitted = true
        unshown = false
        return true
    }

    /// Offscreen render, for tests.
    public func render(_ fb: Framebuffer, to target: MTLTexture, mode: ScalingMode, turns: Int = 0) {
        _ = upload(fb)
        guard let texture, let cb = encode(texture, to: target, size: CGSize(width: target.width, height: target.height), mode: mode, turns: turns) else { return }
        cb.commit(); cb.waitUntilCompleted()
    }

    private func encode(_ texture: MTLTexture, to target: MTLTexture, size: CGSize, mode: ScalingMode, turns: Int) -> MTLCommandBuffer? {
        let guest = CGSize(width: texture.width, height: texture.height)
        let r = ViewportLayout.rect(guest: turns & 1 == 1 ? CGSize(width: guest.height, height: guest.width) : guest, drawable: size, mode: mode)
        guard r.width > 0, let cb = queue.makeCommandBuffer() else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        guard let e = cb.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        func x(_ v: CGFloat) -> Float { Float(v / size.width * 2 - 1) }
        func y(_ v: CGFloat) -> Float { Float(1 - v / size.height * 2) }
        var u = Uniforms(rect: .init(x(r.minX), y(r.minY), x(r.maxX), y(r.maxY)),
                         guest: .init(Float(guest.width), Float(guest.height)),
                         scale: turns & 1 == 1 ? .init(Float(r.height / guest.width), Float(r.width / guest.height)) : .init(Float(r.width / guest.width), Float(r.height / guest.height)),
                         mode: mode == .pixelPerfect ? 0 : mode == .sharpBilinear ? 1 : 2, turns: UInt32(turns & 3))
        e.setRenderPipelineState(pipeline)
        e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        e.setFragmentTexture(texture, index: 0)
        e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        e.endEncoding()
        return cb
    }
}
