import Foundation

public enum ImageFormat: String, Sendable {
    case sparse = "Android sparse", raw = "Raw", qcow2 = "QCOW2", zip = "ZIP archive", payload = "OTA payload"
}

public enum ImageContent: String, Sendable {
    case superPartition = "super (dynamic partitions)", ext4 = "ext4 filesystem", erofs = "EROFS filesystem"
    case f2fs = "F2FS filesystem", gptDisk = "Partitioned disk", boot = "Boot image", vendorBoot = "Vendor boot image"
    case vbmeta = "Verified Boot metadata", kernel = "ARM64 kernel", ramdisk = "Ramdisk", dtbo = "Device tree overlays"
    case archive = "ROM package", unknown = "Unrecognized"
}

public enum ImageArchitecture: String, Sendable {
    case arm64 = "ARM64", arm32 = "32-bit ARM", x86 = "x86", unverified = "Not verified"
}

public struct ImageReport: Sendable, Identifiable {
    public var id: String { name }
    public var name: String
    public var format: ImageFormat
    public var content: ImageContent
    public var architecture = ImageArchitecture.unverified
    /// Size once expanded.
    public var size: Int64
    /// Names inside a super image or GPT disk.
    public var partitions: [String] = []

    /// boot_a.img -> boot
    public var partitionName: String { ImageInspector.baseName(name) }
}

public enum ImageInspector {
    public static func baseName(_ file: String) -> String {
        var n = (file as NSString).lastPathComponent
        for ext in [".img", ".raw", ".bin", ".qcow2"] where n.lowercased().hasSuffix(ext) { n.removeLast(ext.count); break }
        for s in ["_a", "_b"] where n.hasSuffix(s) { n.removeLast(2); break }
        return n
    }

    public static func inspect(_ url: URL, scanArchitecture: Bool = true) throws -> ImageReport {
        let file = try FileReader(url)
        guard file.size > 0 else { throw MDError("\(url.lastPathComponent) is empty") }
        return try inspect(file, name: url.lastPathComponent, scanArchitecture: scanArchitecture)
    }

    public static func inspect(_ file: BlockReader, name: String, scanArchitecture: Bool = true) throws -> ImageReport {
        let head = try file.read(0, 8192)
        var rep = ImageReport(name: name, format: .raw, content: .unknown, size: file.size)
        if head.hasBytes([0x50, 0x4B, 3, 4]) { rep.format = .zip; rep.content = .archive; return rep }
        if head.hasMagic("CrAU") {
            rep.format = .payload; rep.content = .archive
            rep.partitions = try PayloadImage(file).partitions.map(\.name)
            return rep
        }
        if head.hasBytes([0x51, 0x46, 0x49, 0xFB]) {
            rep.format = .qcow2; rep.content = .gptDisk
            rep.size = Int64(clamping: try head.be(24, as: UInt64.self))
            return rep
        }
        var r = file
        if head.hasBytes(SparseReader.magic) {
            rep.format = .sparse
            r = try SparseReader(file)
            rep.size = r.size
        }
        let h = try r.read(0, 8192)
        if h.hasMagic("ANDROID!") {
            rep.content = .boot
            if let b = try? BootImage(try r.read(0, Int(min(r.size, 256 << 20)))), let k = try? Unpack.any(b.kernel) {
                rep.architecture = kernelArch(k)
            }
        } else if h.hasMagic("VNDRBOOT") { rep.content = .vendorBoot
        } else if h.hasMagic("AVB0") { rep.content = .vbmeta
        } else if h.hasBytes([0xD7, 0xB7, 0xAB, 0x1E]) { rep.content = .dtbo
        } else if kernelArch(h) == .arm64 { rep.content = .kernel; rep.architecture = .arm64
        } else if h.hasMagic("EFI PART", at: 512) {
            rep.content = .gptDisk
            rep.partitions = try GPTDisk.read(r).map(\.name)
        } else if h.count >= 4100, try h.le(4096, as: UInt32.self) == SuperImage.geometryMagic {
            rep.content = .superPartition
            // The unused A/B slot is listed with no data.
            rep.partitions = try SuperImage(r).partitions.filter { $0.reader.size > 0 }.map(\.name)
        } else if h.hasBytes([0x53, 0xEF], at: 1080) { rep.content = .ext4
        } else if h.hasBytes([0xE2, 0xE1, 0xF5, 0xE0], at: 1024) { rep.content = .erofs
        } else if h.hasBytes([0x10, 0x20, 0xF5, 0xF2], at: 1024) { rep.content = .f2fs
        } else if h.hasMagic("070701") { rep.content = .ramdisk
        } else if h.hasBytes([0x1F, 0x8B]) || h.hasBytes([0x02, 0x21, 0x4C, 0x18]), r.size < 256 << 20 {
            let d = try Unpack.any(try r.read(0, Int(r.size)))
            if kernelArch(d) == .arm64 { rep.content = .kernel; rep.architecture = .arm64 }
            else if d.hasMagic("070701") { rep.content = .ramdisk }
        }
        if scanArchitecture, [.superPartition, .ext4, .erofs, .gptDisk].contains(rep.content) {
            rep.architecture = try scanELF(r)
        }
        return rep
    }

    static func kernelArch(_ d: Data) -> ImageArchitecture { d.hasMagic("ARM\u{64}", at: 56) ? .arm64 : .unverified }

    /// Counts ELF machine types at block starts. Compressed EROFS often hides them, so "unverified" is a normal answer.
    static func scanELF(_ r: BlockReader) throws -> ImageArchitecture {
        var counts: [UInt16: Int] = [:]
        var pos: Int64 = 0
        while pos < r.size {
            try Task.checkCancellation()
            let d = try autoreleasepool { try r.read(pos, 4 << 20) }
            d.withUnsafeBytes { p in
                var o = 0
                while o + 20 <= p.count {
                    if p.loadUnaligned(fromByteOffset: o, as: UInt32.self) == 0x464C_457F {
                        counts[p.loadUnaligned(fromByteOffset: o + 18, as: UInt16.self), default: 0] += 1
                    }
                    o += 4096
                }
            }
            if counts.values.max() ?? 0 >= 32 { break }
            pos += Int64(d.count)
        }
        // Skip a stray match: BPF objects (247) and firmware blobs are also ELF.
        let known = counts.filter { [183, 40, 62, 3].contains($0.key) }
        switch known.max(by: { $0.value < $1.value })?.key {
        case 183: return .arm64
        case 40: return .arm32
        case 62, 3: return .x86
        default: return .unverified
        }
    }
}
