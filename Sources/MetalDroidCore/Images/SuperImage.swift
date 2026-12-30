import CryptoKit
import Foundation

/// Android dynamic-partition ("super") metadata, read and written natively so lpunpack/lpmake are optional.
public struct SuperImage {
    public struct Partition {
        public let name: String
        public let reader: BlockReader
    }
    public let partitions: [Partition]

    static let geometryMagic: UInt32 = 0x616C_4467
    static let headerMagic: UInt32 = 0x414C_5030
    private static let sector: Int64 = 512

    public init(_ r: BlockReader) throws {
        var geometry: Data?
        for off in [Int64(4096), 8192] {
            let g = try r.read(off, 4096)
            if g.count == 4096, try g.le(0, as: UInt32.self) == Self.geometryMagic,
               try Self.checksumOK(g, length: Int(g.le(4, as: UInt32.self)), field: 8) { geometry = g; break }
        }
        guard let geometry else { throw MDError("Not a super image, or its geometry is damaged") }
        let maxSize = Int(try geometry.le(40, as: UInt32.self)), slots = Int(try geometry.le(44, as: UInt32.self))
        guard maxSize > 0, maxSize <= 1 << 24, slots > 0, slots <= 8 else { throw MDError("Super geometry is invalid") }

        // Slot 0 first, then the other slots and the backups.
        var failure: Error = MDError("Super metadata is damaged")
        for i in 0..<slots * 2 {
            do {
                partitions = try Self.parse(try r.read(12288 + Int64(i * maxSize), maxSize), r)
                return
            } catch { failure = error }
        }
        throw failure
    }

    private static func checksumOK(_ d: Data, length: Int, field: Int) throws -> Bool {
        guard length >= field + 32 else { return false }
        var copy = try d.sub(0, length)
        let stored = try copy.sub(field, 32)
        copy.replaceSubrange(field..<field + 32, with: Data(count: 32))
        return Data(SHA256.hash(data: copy)) == stored
    }

    private static func parse(_ m: Data, _ r: BlockReader) throws -> [Partition] {
        guard try m.le(0, as: UInt32.self) == headerMagic else { throw MDError("Super metadata is missing") }
        let headerSize = Int(try m.le(8, as: UInt32.self)), tablesSize = Int(try m.le(44, as: UInt32.self))
        guard try checksumOK(m, length: headerSize, field: 12) else { throw MDError("Super metadata checksum is wrong") }
        let tables = try m.sub(headerSize, tablesSize)
        guard Data(SHA256.hash(data: tables)) == (try m.sub(48, 32)) else { throw MDError("Super table checksum is wrong") }

        func table(_ i: Int) throws -> [Data] {
            let off = Int(try m.le(80 + i * 12, as: UInt32.self)), n = Int(try m.le(84 + i * 12, as: UInt32.self))
            let size = Int(try m.le(88 + i * 12, as: UInt32.self))
            guard n * max(size, 1) <= tables.count else { throw MDError("Super table is invalid") }
            return try (0..<n).map { try tables.sub(off + $0 * size, size) }
        }
        let extents = try table(1)
        return try table(0).map { p in
            let first = Int(try p.le(40, as: UInt32.self)), count = Int(try p.le(44, as: UInt32.self))
            guard first + count <= extents.count else { throw MDError("Super extent table is invalid") }
            let seg = SegmentReader()
            for e in extents[first..<first + count] {
                let sectors: UInt64 = try e.le(0), start: UInt64 = try e.le(12)
                let type: UInt32 = try e.le(8), source: UInt32 = try e.le(20)
                guard sectors < 1 << 40, start < 1 << 40 else { throw MDError("Super extent is invalid") }
                if type == 1 { seg.append(nil, length: Int64(sectors) * sector); continue }
                guard source == 0 else { throw MDError("Super images split across several devices are not supported") }
                guard Int64(start + sectors) * sector <= r.size else { throw MDError("Super image is truncated") }
                seg.append(r, offset: Int64(start) * sector, length: Int64(sectors) * sector)
            }
            return Partition(name: try p.cString(0, 36), reader: seg)
        }
    }

    /// Lays partitions out in a new super image. Returned reader is lazy; nothing is copied yet.
    public static func build(_ parts: [Partition]) throws -> BlockReader {
        let align: Int64 = 1 << 20, slots = 2, maxSize = 65536
        var pTable = Data(), eTable = Data(), cursor = align
        let body = SegmentReader()
        for (i, p) in parts.enumerated() {
            guard p.name.utf8.count < 36 else { throw MDError("Partition name \(p.name) is too long") }
            let len = alignUp(p.reader.size, 4096)
            pTable.putPadded(p.name, 36)
            for v in [UInt32(1), UInt32(eTable.count / 24), len > 0 ? 1 : 0, 1] { pTable.put(v) }
            guard len > 0 else { continue }
            eTable.put(UInt64(len / sector)); eTable.put(UInt32(0))
            eTable.put(UInt64(cursor / sector)); eTable.put(UInt32(0))
            body.append(p.reader, length: p.reader.size)
            let next = alignUp(cursor + len, align)
            body.append(nil, length: next - cursor - p.reader.size)
            cursor = next
            _ = i
        }
        let total = cursor + align
        var gTable = Data()
        for (name, size) in [("default", UInt64(0)), ("metaldroid", UInt64(total))] {
            gTable.putPadded(name, 36); gTable.put(UInt32(0)); gTable.put(size)
        }
        var dTable = Data()
        dTable.put(UInt64(align / sector)); dTable.put(UInt32(align)); dTable.put(UInt32(0))
        dTable.put(UInt64(total)); dTable.putPadded("super", 36); dTable.put(UInt32(0))

        let tables = pTable + eTable + gTable + dTable
        var h = Data()
        h.put(headerMagic); h.put(UInt16(10)); h.put(UInt16(0)); h.put(UInt32(128))
        h.append(Data(count: 32)); h.put(UInt32(tables.count)); h.append(Data(SHA256.hash(data: tables)))
        var off = 0
        for (t, size) in [(pTable, 52), (eTable, 24), (gTable, 48), (dTable, 64)] {
            h.put(UInt32(off)); h.put(UInt32(t.count / size)); h.put(UInt32(size))
            off += t.count
        }
        h.replaceSubrange(12..<44, with: Data(SHA256.hash(data: h)))
        var meta = h + tables
        guard meta.count <= maxSize else { throw MDError("Too many partitions for one super image") }
        meta.pad(to: maxSize)

        var g = Data()
        g.put(geometryMagic); g.put(UInt32(52)); g.append(Data(count: 32))
        g.put(UInt32(maxSize)); g.put(UInt32(slots)); g.put(UInt32(4096))
        g.replaceSubrange(8..<40, with: Data(SHA256.hash(data: g)))
        g.pad(to: 4096)

        var head = Data(count: 4096) + g + g
        for _ in 0..<slots * 2 { head.append(meta) }
        head.pad(to: Int(align))

        let out = SegmentReader()
        out.append(DataReader(head), length: align)
        out.append(body, length: body.size)
        out.append(nil, length: align)
        return out
    }
}
