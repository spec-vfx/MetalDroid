import Compression
import Foundation

public struct BootImage {
    public var kernel = Data()
    public var ramdisk = Data()
    public var dtb = Data()
    public var cmdline = ""
    /// Newline-separated androidboot.* parameters from a v4 vendor_boot.
    public var bootconfig = ""
    public let version: Int

    public init(_ d: Data) throws {
        if d.hasMagic("ANDROID!") {
            version = Int(try d.le(40, as: UInt32.self))
            guard version <= 4 else { throw MDError("Boot image header version \(version) is not supported") }
            let kSize = Int(try d.le(8, as: UInt32.self))
            if version >= 3 {
                let rSize = Int(try d.le(12, as: UInt32.self))
                kernel = try d.sub(4096, kSize)
                ramdisk = try d.sub(4096 + alignUp(kSize, 4096), rSize)
                cmdline = try d.cString(44, 1536)
            } else {
                let page = Int(try d.le(36, as: UInt32.self)), rSize = Int(try d.le(16, as: UInt32.self))
                guard page >= 2048, page <= 65536 else { throw MDError("Boot image page size is invalid") }
                var off = page
                kernel = try d.sub(off, kSize); off += alignUp(kSize, page)
                ramdisk = try d.sub(off, rSize); off += alignUp(rSize, page)
                off += alignUp(Int(try d.le(24, as: UInt32.self)), page)
                cmdline = [try d.cString(64, 512), try d.cString(608, 1024)].filter { !$0.isEmpty }.joined(separator: " ")
                if version >= 1 { off += alignUp(Int(try d.le(1632, as: UInt32.self)), page) }
                if version == 2 { dtb = try d.sub(off, Int(try d.le(1648, as: UInt32.self))) }
            }
        } else if d.hasMagic("VNDRBOOT") {
            version = Int(try d.le(8, as: UInt32.self))
            let page = Int(try d.le(12, as: UInt32.self)), rSize = Int(try d.le(24, as: UInt32.self))
            guard (3...4).contains(version), page >= 2048, page <= 65536 else {
                throw MDError("vendor_boot header is not supported")
            }
            cmdline = try d.cString(28, 2048)
            let dtbSize = Int(try d.le(2100, as: UInt32.self))
            let rOff = alignUp(version == 4 ? 2128 : 2112, page), dOff = rOff + alignUp(rSize, page)
            dtb = try d.sub(dOff, dtbSize)
            guard version == 4 else { ramdisk = try d.sub(rOff, rSize); return }
            let tSize = Int(try d.le(2112, as: UInt32.self)), n = Int(try d.le(2116, as: UInt32.self))
            let eSize = Int(try d.le(2120, as: UInt32.self)), cSize = Int(try d.le(2124, as: UInt32.self))
            let tOff = dOff + alignUp(dtbSize, page)
            for i in 0..<min(n, 64) {
                let e = try d.sub(tOff + i * eSize, eSize)
                // Type 2 is the recovery ramdisk; a normal boot must not include it.
                if try e.le(8, as: UInt32.self) == 2 { continue }
                let part = try d.sub(rOff + Int(try e.le(4, as: UInt32.self)), Int(try e.le(0, as: UInt32.self)))
                ramdisk.append(try Unpack.any(part)); ramdisk.pad(to: 4)
            }
            bootconfig = String(decoding: try d.sub(tOff + alignUp(tSize, page), cSize), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        } else {
            throw MDError("Not an Android boot image")
        }
    }
}

public enum Unpack {
    /// Expands gzip or legacy-LZ4 payloads; returns anything else unchanged.
    public static func any(_ d: Data) throws -> Data {
        if d.hasBytes([0x1F, 0x8B]) { return try gzip(d) }
        if d.hasBytes([0x02, 0x21, 0x4C, 0x18]) { return try lz4Legacy(d) }
        return d
    }

    static func gzip(_ d: Data) throws -> Data {
        guard d.count > 18 else { throw MDError("gzip data is truncated") }
        let flags = d[d.startIndex + 3]
        var off = 10
        if flags & 4 != 0 { off += 2 + Int(try d.le(off, as: UInt16.self)) }
        for bit in [UInt8(8), 16] where flags & bit != 0 {
            while try d.le(off, as: UInt8.self) != 0 { off += 1 }
            off += 1
        }
        if flags & 2 != 0 { off += 2 }
        let out = try stream(try d.sub(off, d.count - off), COMPRESSION_ZLIB)
        guard !out.isEmpty else { throw MDError("gzip data is damaged") }
        return out
    }

    static func stream(_ d: Data, _ algorithm: compression_algorithm, limit: Int = 1 << 31) throws -> Data {
        let cap = 1 << 20
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: cap)
        defer { buf.deallocate() }
        var s = compression_stream(dst_ptr: buf, dst_size: 0, src_ptr: UnsafePointer(buf), src_size: 0, state: nil)
        guard compression_stream_init(&s, COMPRESSION_STREAM_DECODE, algorithm) == COMPRESSION_STATUS_OK else {
            throw MDError("Can't start decompression")
        }
        defer { compression_stream_destroy(&s) }
        var out = Data()
        try d.withUnsafeBytes { p in
            guard let base = p.bindMemory(to: UInt8.self).baseAddress else { return }
            s.src_ptr = base; s.src_size = p.count
            while true {
                s.dst_ptr = buf; s.dst_size = cap
                let r = compression_stream_process(&s, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                out.append(buf, count: cap - s.dst_size)
                guard out.count <= limit else { throw MDError("Decompressed data is unexpectedly large") }
                if r == COMPRESSION_STATUS_END { return }
                guard r == COMPRESSION_STATUS_OK, s.dst_size < cap || s.src_size > 0 else {
                    throw MDError("Compressed data is damaged")
                }
            }
        }
        return out
    }

    /// Kernel-style LZ4: magic, then [size][block] with 8 MB blocks; archives may be concatenated.
    static func lz4Legacy(_ d: Data) throws -> Data {
        var out = Data(), off = 4
        let cap = 8 << 20
        var buf = [UInt8](repeating: 0, count: cap)
        while off + 4 <= d.count {
            let n = Int(try d.le(off, as: UInt32.self))
            off += 4
            if n == 0x184C_2102 { continue }
            if n == 0 { break }
            // The kernel build appends the uncompressed size; it is not another block.
            if n > d.count - off { break }
            let got = try d.sub(off, n).withUnsafeBytes {
                compression_decode_buffer(&buf, cap, $0.bindMemory(to: UInt8.self).baseAddress!, n, nil, COMPRESSION_LZ4_RAW)
            }
            guard got > 0 else { throw MDError("LZ4 data is damaged") }
            out.append(contentsOf: buf[0..<got])
            off += n
        }
        return out
    }
}

/// Minimal "newc" cpio writer, used to add files to a ramdisk.
public enum Cpio {
    public static func archive(_ files: [(name: String, data: Data)]) -> Data {
        var out = Data()
        for (i, f) in (files + [("TRAILER!!!", Data())]).enumerated() {
            let trailer = i == files.count
            let fields = [trailer ? 0 : 900_000 + i, trailer ? 0 : 0o100644, 0, 0, 1, 0, f.data.count, 0, 0, 0, 0,
                          f.name.utf8.count + 1, 0]
            out.append(Data(("070701" + fields.map { String(format: "%08X", $0) }.joined()).utf8))
            out.append(Data(f.name.utf8)); out.append(0); out.pad(to: 4)
            out.append(f.data); out.pad(to: 4)
        }
        return out
    }
}

extension Cpio {
    /// Files in one or more concatenated newc archives.
    static func entries(_ d: Data) -> [(name: String, data: Data)] {
        var out: [(name: String, data: Data)] = [], off = 0
        func hex(_ field: Int) -> Int? {
            (try? d.sub(off + 6 + field * 8, 8)).flatMap { Int(String(decoding: $0, as: UTF8.self), radix: 16) }
        }
        while off + 110 <= d.count {
            // Zero padding may separate archives.
            guard d.hasMagic("07070", at: off) else {
                guard (try? d.sub(off, 4).isAllZero) == true else { break }
                off += 4; continue
            }
            guard let size = hex(6), let n = hex(11), n > 0, let name = try? d.cString(off + 110, n) else { break }
            let start = alignUp(off + 110 + n, 4)
            guard let body = try? d.sub(start, size) else { break }
            if name != "TRAILER!!!" { out.append((name, body)) }
            off = alignUp(start + size, 4)
        }
        return out
    }
}

public enum BootConfigTrailer {
    /// Appends bootconfig to a ramdisk in the layout the kernel looks for.
    public static func append(_ text: String, to ramdisk: Data) -> Data {
        var out = ramdisk
        out.pad(to: 4)
        var body = Data(text.utf8); body.append(0); body.pad(to: 4)
        out.append(body)
        out.put(UInt32(body.count))
        out.put(body.reduce(UInt32(0)) { $0 &+ UInt32($1) })
        out.append(Data("#BOOTCONFIG\n".utf8))
        return out
    }
}

public enum VBMeta {
    /// Sets HASHTREE_DISABLED | VERIFICATION_DISABLED in a copy of a vbmeta image.
    public static func disablingVerification(_ d: Data) throws -> Data {
        guard d.hasMagic("AVB0"), d.count >= 256 else { throw MDError("Not a vbmeta image") }
        var out = Data(d)
        out[123] |= 3
        return out
    }
}
