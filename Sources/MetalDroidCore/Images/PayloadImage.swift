import CBZip2
import Compression
import CryptoKit
import Foundation

/// payload.bin from an A/B OTA. Full OTAs extract natively; incremental ones cannot,
/// because they are patches against a phone's existing partitions.
public final class PayloadImage {
    public struct Operation { let type: UInt64, dataOffset: Int64, dataLength: Int, extents: [(Int64, Int64)] }
    public struct Partition { public let name: String, size: Int64; let hash: Data, operations: [Operation] }

    public let partitions: [Partition]
    public let isIncremental: Bool
    private let reader: BlockReader, dataStart: Int64, blockSize: Int64

    public init(_ r: BlockReader) throws {
        let h = try r.read(0, 24)
        guard h.hasMagic("CrAU"), try h.be(4, as: UInt64.self) == 2 else { throw MDError("Not a version 2 payload.bin") }
        let mSize: UInt64 = try h.be(12), sSize: UInt32 = try h.be(20)
        guard mSize < 1 << 28 else { throw MDError("payload.bin manifest is invalid") }
        let m = try r.read(24, Int(mSize))
        guard m.count == Int(mSize) else { throw MDError("payload.bin is truncated") }
        let f = try Proto.fields(m)
        reader = r
        dataStart = 24 + Int64(mSize) + Int64(sSize)
        blockSize = Int64(f.first { $0.id == 3 }?.value ?? 4096)
        guard blockSize > 0, blockSize <= 1 << 20 else { throw MDError("payload.bin block size is invalid") }
        let bs = blockSize
        partitions = try f.filter { $0.id == 13 }.map { p in
            let pf = try Proto.fields(p.bytes)
            let info = try Proto.fields(pf.first { $0.id == 7 }?.bytes ?? Data())
            let ops = try pf.filter { $0.id == 8 }.map { o in
                let of = try Proto.fields(o.bytes)
                func v(_ id: Int) -> UInt64 { of.first { $0.id == id }?.value ?? 0 }
                guard v(2) < 1 << 40, v(3) < 1 << 31 else { throw MDError("payload.bin operation is invalid") }
                return Operation(type: v(1), dataOffset: Int64(v(2)), dataLength: Int(v(3)),
                                 extents: try of.filter { $0.id == 6 }.map { e in
                    let ef = try Proto.fields(e.bytes)
                    let start = ef.first { $0.id == 1 }?.value ?? 0, n = ef.first { $0.id == 2 }?.value ?? 0
                    guard start < 1 << 32, n < 1 << 32 else { throw MDError("payload.bin extent is invalid") }
                    return (Int64(start) * bs, Int64(n) * bs)
                })
            }
            return Partition(name: String(decoding: pf.first { $0.id == 1 }?.bytes ?? Data(), as: UTF8.self),
                             size: Int64(clamping: info.first { $0.id == 1 }?.value ?? 0),
                             hash: info.first { $0.id == 2 }?.bytes ?? Data(), operations: ops)
        }
        isIncremental = (f.first { $0.id == 12 }?.value ?? 0) != 0
    }

    public func extract(_ p: Partition, to url: URL, progress: ((Double) -> Void)? = nil) throws {
        guard !isIncremental else { throw MDError("This is an incremental OTA. Download the full OTA package instead.") }
        let w = try SparseFileWriter(url, size: p.size)
        for (i, op) in p.operations.enumerated() {
            try Task.checkCancellation()
            let expected = op.extents.reduce(0) { $0 + $1.1 }
            var out: Data
            switch op.type {
            case 6, 7: continue
            case 0, 1, 8:
                let raw = try reader.read(dataStart + op.dataOffset, op.dataLength)
                guard raw.count == op.dataLength else { throw MDError("payload.bin is truncated") }
                out = op.type == 0 ? raw : op.type == 1 ? try Self.bunzip(raw, Int(expected))
                    : try Unpack.stream(raw, COMPRESSION_LZMA, limit: Int(expected))
            default:
                throw MDError("\(p.name) uses OTA operation \(op.type), which MetalDroid can't decode. Extract it with payload-dumper-go and import the .img files.")
            }
            guard Int64(out.count) <= expected else { throw MDError("payload.bin operation is invalid") }
            var pos = 0
            for (start, len) in op.extents where pos < out.count {
                let n = min(Int(len), out.count - pos)
                guard start + Int64(n) <= p.size else { throw MDError("payload.bin extent is outside the partition") }
                try w.write(try out.sub(pos, n), at: start)
                pos += n
            }
            out = Data()
            progress?(Double(i + 1) / Double(p.operations.count))
        }
        if !p.hash.isEmpty {
            let r = try FileReader(url)
            var sha = SHA256(), pos: Int64 = 0
            while pos < r.size {
                try Task.checkCancellation()
                let d = try r.read(pos, 4 << 20)
                sha.update(data: d); pos += Int64(d.count)
            }
            guard Data(sha.finalize()) == p.hash else { throw MDError("\(p.name) failed its checksum after extraction") }
        }
    }

    private static func bunzip(_ d: Data, _ size: Int) throws -> Data {
        var out = Data(count: size), n = UInt32(size)
        let r = out.withUnsafeMutableBytes { o in
            d.withUnsafeBytes { i in
                BZ2_bzBuffToBuffDecompress(o.bindMemory(to: CChar.self).baseAddress, &n,
                    UnsafeMutablePointer(mutating: i.bindMemory(to: CChar.self).baseAddress), UInt32(d.count), 0, 0)
            }
        }
        guard r == BZ_OK else { throw MDError("bzip2 data in payload.bin is damaged") }
        return try out.sub(0, Int(n))
    }
}

enum Proto {
    struct Field { let id: Int, value: UInt64, bytes: Data }

    static func fields(_ d: Data) throws -> [Field] {
        var out: [Field] = [], i = d.startIndex
        func varint() throws -> UInt64 {
            var v: UInt64 = 0, shift: UInt64 = 0
            while i < d.endIndex, shift < 64 {
                let b = d[i]; i += 1
                v |= UInt64(b & 0x7F) << shift
                if b & 0x80 == 0 { return v }
                shift += 7
            }
            throw MDError("payload.bin manifest is damaged")
        }
        while i < d.endIndex {
            let key = try varint(), id = Int(truncatingIfNeeded: key >> 3)
            switch key & 7 {
            case 0: out.append(.init(id: id, value: try varint(), bytes: Data()))
            case 1, 2, 5:
                let n = key & 7 == 2 ? try varint() : key & 7 == 1 ? 8 : 4
                guard n <= UInt64(d.endIndex - i) else { throw MDError("payload.bin manifest is damaged") }
                out.append(.init(id: id, value: 0, bytes: d[i..<i + Int(n)])); i += Int(n)
            default: throw MDError("payload.bin manifest is damaged")
            }
        }
        return out
    }
}
