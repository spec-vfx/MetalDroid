import Foundation

/// Reads files inside a raw ext4 image and replaces their contents in place. A replacement must be exactly as long
/// as the original, so no block, inode or directory ever changes.
final class Ext4Image {
    private let file: FileHandle
    private let blockSize: Int, firstBlock: Int, inodesPerGroup: Int, inodeSize: Int, descriptorSize: Int
    struct Node { let data: Data; let size: Int; var isDirectory: Bool { ((try? data.le(0) as UInt16) ?? 0) & 0xF000 == 0x4000 } }

    init(_ url: URL, writable: Bool = false) throws {
        file = try writable ? FileHandle(forUpdating: url) : FileHandle(forReadingFrom: url)
        try file.seek(toOffset: 1024)
        guard let sb = try file.read(upToCount: 1024), sb.count == 1024, try sb.le(56) as UInt16 == 0xEF53 else { throw MDError("\(url.lastPathComponent) isn't a raw ext4 image") }
        let shift = try sb.le(24) as UInt32, wide = try (sb.le(96) as UInt32) & 0x80 != 0
        guard shift <= 6 else { throw MDError("\(url.lastPathComponent) is damaged") }
        blockSize = 1024 << shift
        firstBlock = Int(try sb.le(20) as UInt32); inodesPerGroup = Int(try sb.le(40) as UInt32)
        // Files that share blocks can't be changed on their own.
        guard try !writable || (sb.le(100) as UInt32) & 0x4000 == 0 else { throw MDError("\(url.lastPathComponent) is a read-only image") }
        inodeSize = Int(try sb.le(88) as UInt16); descriptorSize = wide ? Int(try sb.le(254) as UInt16) : 32
        guard inodesPerGroup > 0, inodeSize >= 128, descriptorSize >= 32 else { throw MDError("\(url.lastPathComponent) is damaged") }
    }
    deinit { try? file.close() }

    private func at(_ offset: Int, _ n: Int) throws -> Data {
        try file.seek(toOffset: UInt64(offset))
        guard let d = try file.read(upToCount: n), d.count == n else { throw MDError("The image ends too early") }
        return d
    }
    private func inode(_ i: Int) throws -> Node {
        guard i > 0 else { throw MDError("The image is damaged") }
        let (group, index) = (i - 1).quotientAndRemainder(dividingBy: inodesPerGroup)
        let d = try at((firstBlock + 1) * blockSize + group * descriptorSize, descriptorSize)
        let table = Int(try d.le(8) as UInt32) | (descriptorSize >= 64 ? Int(try d.le(40) as UInt32) << 32 : 0)
        let n = try at(table * blockSize + index * inodeSize, inodeSize)
        return Node(data: n, size: Int(try n.le(4) as UInt32) | Int(try n.le(108) as UInt32) << 32)
    }

    /// Offset in the file, offset in the image, length. Whole blocks.
    private func extents(_ h: Data, _ level: Int = 0) throws -> [(Int, Int, Int)] {
        guard try h.le(0) as UInt16 == 0xF30A, level < 6 else { throw MDError("The image stores files in a way MetalDroid can't change") }
        let count = Int(try h.le(2) as UInt16), depth = try h.le(6) as UInt16
        var out: [(Int, Int, Int)] = []
        for i in 0..<count {
            let e = 12 + 12 * i
            if depth > 0 {
                let block = Int(try h.le(e + 4) as UInt32) | Int(try h.le(e + 8) as UInt16) << 32
                out += try extents(at(block * blockSize, blockSize), level + 1)
            } else {
                let n = Int(try h.le(e + 4) as UInt16)
                guard n <= 32768 else { throw MDError("The image has an unwritten file, which MetalDroid can't change") }
                let block = Int(try h.le(e + 8) as UInt32) | Int(try h.le(e + 6) as UInt16) << 32
                out.append((Int(try h.le(e) as UInt32) * blockSize, block * blockSize, n * blockSize))
            }
        }
        return out
    }
    private func pieces(_ n: Node) throws -> [(Int, Int, Int)] {
        try extents(Data(n.data[(n.data.startIndex + 40)..<(n.data.startIndex + 100)])).filter { $0.0 < n.size }.map { ($0.0, $0.1, min($0.2, n.size - $0.0)) }
    }

    func read(_ n: Node) throws -> Data {
        guard n.size < 1 << 30 else { throw MDError("A file in the image is too large") }
        var out = Data(count: n.size)
        for (o, p, len) in try pieces(n) { out.replaceSubrange(o..<(o + len), with: try at(p, len)) }
        return out
    }
    func overwrite(_ n: Node, _ data: Data) throws {
        let p = try pieces(n)
        // Parts that are all zero may have no blocks behind them, so they must stay zero.
        var end = 0, holes = true
        for (o, _, len) in p { holes = holes && data.sliceIsZero(end, o); end = o + len }
        guard data.count == n.size, holes, data.sliceIsZero(end, n.size) else { throw MDError("The replacement doesn't fit the original file") }
        for (o, at, len) in p {
            try file.seek(toOffset: UInt64(at))
            try file.write(contentsOf: data[(data.startIndex + o)..<(data.startIndex + o + len)])
        }
    }

    func list(_ dir: Node) throws -> [String: Int] {
        let d = try read(dir)
        var o = 0, out: [String: Int] = [:]
        while o + 8 <= d.count {
            let i = Int(try d.le(o) as UInt32), len = Int(try d.le(o + 4) as UInt16), n = Int(d[d.startIndex + o + 6])
            guard len >= 8, o + 8 + n <= d.count else { break }
            if i != 0 { out[String(decoding: d[(d.startIndex + o + 8)..<(d.startIndex + o + 8 + n)], as: UTF8.self)] = i }
            o += len
        }
        return out
    }
    /// nil if there's no such path. Symbolic links aren't followed.
    func find(_ path: String) throws -> Node? {
        var n = try inode(2)
        for part in path.split(separator: "/") {
            guard n.isDirectory, let i = try list(n)[String(part)] else { return nil }
            n = try inode(i)
        }
        return n
    }
    func node(in dir: Node, _ name: String) throws -> Node? { try list(dir)[name].map(inode) }
}

private extension Data {
    func sliceIsZero(_ a: Int, _ b: Int) -> Bool { a >= b || (b <= count && self[(startIndex + a)..<(startIndex + b)].allSatisfy { $0 == 0 }) }
}
