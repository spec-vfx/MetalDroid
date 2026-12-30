import Foundation

/// Builds a GPT disk from partition images. Android finds partitions by GPT name, so
/// loose .img files have to be presented this way.
public enum GPTDisk {
    public struct Entry {
        public let name: String
        public let reader: BlockReader?
        public let size: Int64
        public init(name: String, reader: BlockReader) { self.name = name; self.reader = reader; size = reader.size }
        public init(name: String, blank: Int64) { self.name = name; reader = nil; size = blank }
    }
    public struct Found: Equatable { public let name: String, offset: Int64, size: Int64 }

    private static let sector: Int64 = 512
    private static let linuxData = UUID(uuidString: "0FC63DAF-8483-4772-8E79-3D69D8477DE4")!

    public static func write(_ entries: [Entry], to url: URL, progress: ((Double) -> Void)? = nil) throws {
        guard entries.count <= 128 else { throw MDError("Too many partitions") }
        let align: Int64 = 1 << 20
        var cursor = align, table = Data(), placed: [(Entry, Int64)] = []
        for e in entries {
            let len = alignUp(max(e.size, sector), align)
            table.append(guid(linuxData)); table.append(guid(UUID()))
            table.put(UInt64(cursor / sector)); table.put(UInt64((cursor + len) / sector - 1)); table.put(UInt64(0))
            var name = Data()
            e.name.utf16.prefix(35).forEach { name.put($0) }
            table.append(name); table.append(Data(count: 72 - name.count))
            placed.append((e, cursor))
            cursor += len
        }
        table.append(Data(count: 128 * 128 - table.count))
        let total = cursor + align, last = total / sector - 1, diskID = UUID()

        func header(my: Int64, other: Int64, tableLBA: Int64) -> Data {
            var h = Data("EFI PART".utf8)
            h.put(UInt32(0x10000)); h.put(UInt32(92)); h.put(UInt32(0)); h.put(UInt32(0))
            for v in [my, other, 34, last - 33] { h.put(UInt64(v)) }
            h.append(guid(diskID)); h.put(UInt64(tableLBA))
            h.put(UInt32(128)); h.put(UInt32(128)); h.put(CRC32.of(table))
            var crc = Data(); crc.put(CRC32.of(h))
            h.replaceSubrange(16..<20, with: crc)
            h.pad(to: 512)
            return h
        }
        var mbr = Data(count: 446)
        mbr.append(contentsOf: [0, 0, 2, 0, 0xEE, 0xFF, 0xFF, 0xFF])
        mbr.put(UInt32(1)); mbr.put(UInt32(clamping: last))
        mbr.append(Data(count: 48)); mbr.append(contentsOf: [0x55, 0xAA])

        let w = try SparseFileWriter(url, size: total)
        try w.write(mbr + header(my: 1, other: last, tableLBA: 2) + table, at: 0)
        try w.write(table + header(my: last, other: 1, tableLBA: last - 32), at: (last - 32) * sector)
        let all = max(1, entries.reduce(0) { $0 + ($1.reader?.size ?? 0) })
        var done: Int64 = 0
        for (e, off) in placed {
            guard let r = e.reader else { continue }
            try w.copy(r, to: off) { done += $0; progress?(Double(done) / Double(all)) }
        }
    }

    public static func read(_ r: BlockReader) throws -> [Found] {
        let h = try r.read(512, 512)
        guard h.hasMagic("EFI PART") else { throw MDError("No GPT partition table") }
        let lba: UInt64 = try h.le(72), n: UInt32 = try h.le(80), size: UInt32 = try h.le(84)
        guard n <= 1024, size >= 128, size <= 4096, lba < 1 << 40 else { throw MDError("GPT header is invalid") }
        let t = try r.read(Int64(lba) * sector, Int(n * size))
        return try (0..<Int(n)).compactMap { i in
            let e = try t.sub(i * Int(size), Int(size))
            if try e.sub(0, 16).isAllZero { return nil }
            let first: UInt64 = try e.le(32), lastLBA: UInt64 = try e.le(40)
            guard lastLBA >= first, lastLBA < 1 << 40 else { throw MDError("GPT entry is invalid") }
            let units = try stride(from: 0, to: 72, by: 2).map { try e.le(56 + $0, as: UInt16.self) }.prefix { $0 != 0 }
            return Found(name: String(decoding: units, as: UTF16.self), offset: Int64(first) * sector,
                         size: Int64(lastLBA - first + 1) * sector)
        }
    }

    /// GPT stores the first three GUID fields little-endian.
    private static func guid(_ u: UUID) -> Data {
        let b = withUnsafeBytes(of: u.uuid) { Array($0) }
        return Data([3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15].map { b[$0] })
    }
}
