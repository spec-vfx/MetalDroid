import AVFoundation
import Foundation

/// Fixes for ColorOS ports that only matter in a VM. Each replaces part of a file with something of the same length,
/// so it can run on any image and does nothing the second time.
public enum ColorOSPort {
    struct Edit {
        let file: String, old: Data, new: Data
        /// Trailing spaces keep the length; init ignores them.
        init(_ file: String, line old: String, _ new: String) {
            self.file = file; self.old = Data((old + "\n").utf8)
            self.new = Data((new + String(repeating: " ", count: old.utf8.count - new.utf8.count) + "\n").utf8)
        }
        /// ARM64 instructions.
        init(_ file: String, code old: [UInt32], _ new: [UInt32]) {
            func bytes(_ w: [UInt32]) -> Data { w.reduce(into: Data()) { $0.put($1) } }
            self.file = file; self.old = bytes(old); self.new = bytes(new)
        }
    }
    static let edits = [
        // A phone's density is found late, so ports restart the screen compositor for it. MetalDroid sets it before
        // Android starts, and the restart costs about five seconds. The line stops the log copier instead.
        Edit("/system/etc/init/vndk.rc", line: "    restart surfaceflinger", "    stop seriallogging"),
        // OPPO's crash recorder looks up a hardware service twice, five seconds each, while the whole system waits for it.
        // A VM never has that service, so the lookup call becomes "not found". The code around it already handles that.
        Edit("/system_ext/bin/criticallog", code: [0x9A88_1520, 0x9400_36BC, 0xF901_63E0, 0xD103_83A8], [0x9A88_1520, 0xAA1F_03E0, 0xF901_63E0, 0xD103_83A8]),
        Edit("/system_ext/bin/criticallog", code: [0x9A88_1520, 0x9400_34A5, 0xF812_03A0, 0xD102_03A8], [0x9A88_1520, 0xAA1F_03E0, 0xF812_03A0, 0xD102_03A8]),
    ]
    static let wallpapers = "/my_product/decouping_wallpaper/default/liveWallpaper"

    /// Returns what was changed. An empty list means everything was already in place.
    @discardableResult
    public static func adapt(_ image: URL, log: @escaping @Sendable (String) -> Void = { _ in }) async throws -> [String] {
        let fs = try Ext4Image(image, writable: true)
        var done: [String] = []
        for e in edits {
            guard let n = try fs.find(e.file), var d = try? fs.read(n), let r = d.range(of: e.old) else { continue }
            d.replaceSubrange(r, with: e.new)
            try fs.overwrite(n, d)
            done.append(e.file)
        }
        guard let dir = try fs.find(wallpapers) else { return done }
        let names = try fs.list(dir).keys.filter { $0.hasSuffix(".mp4") }.sorted()
        for name in names {
            try Task.checkCancellation()
            guard let n = try fs.node(in: dir, name) else { continue }
            let old = try fs.read(n)
            guard let new = try await eightBit(old) else { continue }
            log("Converting wallpaper \(name)")
            let spare = old.count - new.count
            guard spare >= 8 else { throw MDError("The converted wallpaper \(name) is too large") }
            // Players skip a "free" box, so it can fill the rest of the old file.
            var box = Data(); withUnsafeBytes(of: UInt32(spare).bigEndian) { box.append(contentsOf: $0) }
            try fs.overwrite(n, new + box + Data("free".utf8) + Data(count: spare - 8))
            done.append("\(wallpapers)/\(name)")
        }
        return done
    }

    /// Re-encodes 10-bit video as 8-bit, which Android's software decoder can play. nil if it's 8-bit already.
    static func eightBit(_ movie: Data) async throws -> Data? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("metaldroid-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("in.mp4"), dest = dir.appendingPathComponent("out.mp4")
        try movie.write(to: source)
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first, let format = try await track.load(.formatDescriptions).first,
              (format.extensions[.bitsPerComponent]?.propertyListRepresentation as? Int) ?? 8 > 8 else { return nil }
        let size = CMVideoFormatDescriptionGetDimensions(format), rate = try await track.load(.nominalFrameRate)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        let writer = try AVAssetWriter(outputURL: dest, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 16_000_000, AVVideoExpectedSourceFrameRateKey: Int(rate.rounded()),
                                              AVVideoProfileLevelKey: "HEVC_Main_AutoLevel"],
        ])
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        guard reader.startReading(), writer.startWriting() else { throw MDError("Can't convert a wallpaper: \((reader.error ?? writer.error)?.localizedDescription ?? "unknown error")") }
        writer.startSession(atSourceTime: .zero)
        while let s = output.copyNextSampleBuffer() {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            guard input.append(s) else { break }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard reader.status == .completed, writer.status == .completed else { throw MDError("Can't convert a wallpaper: \((reader.error ?? writer.error)?.localizedDescription ?? "unknown error")") }
        return try Data(contentsOf: dest)
    }
}
