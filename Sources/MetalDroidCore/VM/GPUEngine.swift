import CFrameRing
import Foundation

/// MetalDroid's own QEMU build plus the gfxstream library from Google's Android Emulator. Together they let
/// Android draw on the Mac's GPU. The library comes from the user's Android SDK, or from Google by way of AndroidTools.
public struct GPUEngine: Equatable, Sendable {
    public let qemu: URL, emulator: URL

    public init(qemu: URL, emulator: URL) { self.qemu = qemu; self.emulator = emulator }

    public static func locate(environment env: [String: String] = ProcessInfo.processInfo.environment,
                              bundle: URL = Bundle.main.bundleURL) -> GPUEngine? {
        let fm = FileManager.default
        let qemus: [String?] = [env["METALDROID_ENGINE"], bundle.appendingPathComponent("Contents/Helpers/metaldroid-qemu").path]
        let sdks: [String?] = [env["ANDROID_HOME"], env["ANDROID_SDK_ROOT"], NSHomeDirectory() + "/Library/Android/sdk", AndroidTools.folder().path]
        guard let q = qemus.lazy.compactMap({ $0 }).first(where: fm.isExecutableFile),
              let s = sdks.lazy.compactMap({ $0 }).first(where: { fm.fileExists(atPath: $0 + "/emulator/lib64/libgfxstream_backend.dylib") })
        else { return nil }
        return GPUEngine(qemu: URL(fileURLWithPath: q), emulator: URL(fileURLWithPath: s + "/emulator"))
    }

    func environment(for screen: DisplayConfig) -> [String: String] {
        ["METALDROID_GFXSTREAM": emulator.path + "/lib64/libgfxstream_backend.dylib",
         "DYLD_LIBRARY_PATH": emulator.path + "/lib64", "ANDROID_EMULATOR_LAUNCHER_DIR": emulator.path,
         "ANDROID_EMU_RENDERER": "host", "ANDROID_EMU_VK_ICD": "moltenvk",
         "METALDROID_WIDTH": "\(screen.width)", "METALDROID_HEIGHT": "\(screen.height)"]
    }
}

/// Guest frames in memory shared with QEMU. Metal draws straight from it, so frames are never copied on this side.
public final class FrameRing: @unchecked Sendable {
    public struct Frame: Equatable {
        public let slot: Int, width: Int, height: Int, stride: Int, rgba: Bool, sequence: UInt64
        /// Byte position of the frame's first pixel from `base`.
        public let offset: Int
    }
    let name: String
    private let ring: UnsafeMutablePointer<frame_ring>
    public let base: UnsafeMutableRawPointer, byteCount: Int

    init(width: Int, height: Int) throws {
        // macOS limits these names to 31 characters.
        name = "/md-" + UUID().uuidString.prefix(18)
        let page = 16384, slot = (width * height * 4 + page - 1) / page * page
        guard let r = frame_ring_create(name, UInt64(slot)) else { throw MDError("Can't create shared memory for the display") }
        ring = r; base = UnsafeMutableRawPointer(r); byteCount = frame_ring_bytes(UInt64(slot))
    }
    deinit { unlink(); frame_ring_close(ring) }

    /// Removes the name once QEMU has the memory open, so nothing outlives a crash.
    func unlink() { frame_ring_unlink(name) }

    public var sequence: UInt64 { frame_ring_sequence(ring) }
    /// Total time QEMU has spent copying frames off the GPU.
    public var copySeconds: Double { Double(frame_ring_copy_ns(ring)) / 1e9 }

    /// Holds the newest frame in place until the next call. Only the renderer may call this.
    public func acquire() -> Frame? {
        var seq: UInt64 = 0
        let s = frame_ring_acquire(ring, &seq)
        guard s < UInt32(FRAME_RING_SLOTS) else { return nil }
        let i = frame_ring_get_info(ring, s), w = Int(i.width), h = Int(i.height), stride = Int(i.stride)
        // The values come from another process, so check them before handing them to Metal.
        guard w > 0, h > 0, w <= 8192, h <= 8192, stride >= w * 4, stride * h <= Int(ring.pointee.slot_size) else { return nil }
        return Frame(slot: Int(s), width: w, height: h, stride: stride, rgba: i.rgba != 0, sequence: seq,
                     offset: Int(FRAME_RING_HEADER) + Int(s) * Int(ring.pointee.slot_size))
    }

    /// Writes a frame the way QEMU does, for tests.
    func publish(width: Int, height: Int, rgba: Bool, _ pixels: Data) {
        let s = frame_ring_free_slot(ring)
        pixels.withUnsafeBytes { _ = memcpy(frame_ring_pixels(ring, s), $0.baseAddress!, $0.count) }
        frame_ring_set_info(ring, s, .init(width: UInt32(width), height: UInt32(height), stride: UInt32(width * 4), rgba: rgba ? 1 : 0))
        frame_ring_publish(ring, s)
    }
}
