import Foundation

/// Random access to an image's logical contents, whatever its on-disk encoding.
public protocol BlockReader: AnyObject {
    var size: Int64 { get }
    /// Returns exactly `count` bytes, or fewer only at the end of the image.
    func read(_ offset: Int64, _ count: Int) throws -> Data
}

public final class FileReader: BlockReader {
    private let fd: Int32
    public let size: Int64

    public init(_ url: URL) throws {
        fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw MDError("Can't open \(url.lastPathComponent): \(String(cString: strerror(errno)))") }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw MDError("\(url.lastPathComponent) is not a regular file")
        }
        size = st.st_size
    }
    deinit { close(fd) }

    public func read(_ offset: Int64, _ count: Int) throws -> Data {
        guard offset >= 0, count > 0, offset < size else { return Data() }
        let want = Int(min(Int64(count), size - offset))
        var d = Data(count: want), done = 0
        try d.withUnsafeMutableBytes { p in
            while done < want {
                let n = pread(fd, p.baseAddress! + done, want - done, offset + Int64(done))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw MDError("Read failed: \(String(cString: strerror(errno)))") }
                done += n
            }
        }
        return d
    }
}

public final class DataReader: BlockReader {
    let data: Data
    public init(_ d: Data) { data = Data(d) }
    public var size: Int64 { Int64(data.count) }
    public func read(_ offset: Int64, _ count: Int) throws -> Data {
        guard offset >= 0, count > 0, offset < size else { return Data() }
        return try data.sub(Int(offset), min(count, data.count - Int(offset)))
    }
}

/// Concatenation of ranges of other readers; nil reader means zeros.
final class SegmentReader: BlockReader {
    struct Segment { let start: Int64, length: Int64, reader: BlockReader?, offset: Int64 }
    private var segments: [Segment] = []
    private(set) var size: Int64 = 0

    func append(_ reader: BlockReader?, offset: Int64 = 0, length: Int64) {
        guard length > 0 else { return }
        segments.append(.init(start: size, length: length, reader: reader, offset: offset))
        size += length
    }

    func read(_ offset: Int64, _ count: Int) throws -> Data {
        guard offset >= 0, count > 0, offset < size else { return Data() }
        let end = min(size, offset + Int64(count))
        var out = Data(capacity: Int(end - offset)), pos = offset
        var lo = 0, hi = segments.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if segments[mid].start <= pos { lo = mid } else { hi = mid - 1 }
        }
        while pos < end {
            let s = segments[lo]
            let n = Int(min(end, s.start + s.length) - pos)
            if let r = s.reader {
                let d = try r.read(s.offset + pos - s.start, n)
                out.append(d)
                if d.count < n { out.append(Data(count: n - d.count)) }
            } else {
                out.append(Data(count: n))
            }
            pos += Int64(n); lo += 1
        }
        return out
    }
}

/// Android sparse image, exposed as its expanded contents.
public final class SparseReader: BlockReader {
    public static let magic: [UInt8] = [0x3A, 0xFF, 0x26, 0xED]

    private final class Fill: BlockReader {
        let pattern: Data, size: Int64
        init(_ p: Data, _ s: Int64) { pattern = p; size = s }
        func read(_ offset: Int64, _ count: Int) throws -> Data {
            let n = Int(min(Int64(count), size - offset))
            let phase = Int(offset % 4)
            var d = Data(capacity: n + 8)
            while d.count < n + phase { d.append(pattern) }
            return try d.sub(phase, n)
        }
    }

    private let map = SegmentReader()
    public var size: Int64 { map.size }

    public init(_ base: BlockReader) throws {
        let h = try base.read(0, 28)
        guard h.hasBytes(Self.magic) else { throw MDError("Not an Android sparse image") }
        let fileHeader: UInt16 = try h.le(8), chunkHeader: UInt16 = try h.le(10)
        let block = Int64(try h.le(12, as: UInt32.self)), total = Int64(try h.le(16, as: UInt32.self))
        let chunks = try h.le(20, as: UInt32.self)
        guard block > 0, block % 4 == 0, block <= 1 << 20, fileHeader >= 28, chunkHeader >= 12 else {
            throw MDError("Sparse image header is invalid")
        }
        var pos = Int64(fileHeader)
        for _ in 0..<chunks {
            let c = try base.read(pos, 12)
            let type: UInt16 = try c.le(0)
            let length = Int64(try c.le(4, as: UInt32.self)) * block
            let stored = Int64(try c.le(8, as: UInt32.self))
            let body = pos + Int64(chunkHeader)
            guard stored >= Int64(chunkHeader), pos + stored <= base.size else {
                throw MDError("Sparse image is truncated. Download it again.")
            }
            switch type {
            case 0xCAC1:
                guard stored - Int64(chunkHeader) == length else { throw MDError("Sparse image has a damaged chunk") }
                map.append(base, offset: body, length: length)
            case 0xCAC2:
                let v = try base.read(body, 4)
                map.append(v.isAllZero ? nil : Fill(v, length), length: length)
            case 0xCAC3: map.append(nil, length: length)
            case 0xCAC4: break
            default: throw MDError("Sparse image has an unknown chunk type")
            }
            pos += stored
        }
        guard map.size == total * block else { throw MDError("Sparse image is one part of a split set or is damaged") }
    }

    public func read(_ offset: Int64, _ count: Int) throws -> Data { try map.read(offset, count) }
}

public enum ImageOpener {
    /// Opens raw or sparse files transparently.
    public static func open(_ url: URL) throws -> BlockReader {
        let f = try FileReader(url)
        return try f.read(0, 4).hasBytes(SparseReader.magic) ? SparseReader(f) : f
    }
}

/// Writes files with holes where the data is zero.
public final class SparseFileWriter {
    private let fd: Int32
    public init(_ url: URL, size: Int64) throws {
        fd = open(url.path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw MDError("Can't create \(url.lastPathComponent): \(String(cString: strerror(errno)))") }
        guard ftruncate(fd, size) == 0 else {
            close(fd)
            throw MDError("Can't size \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
    }
    deinit { close(fd) }

    public func write(_ d: Data, at offset: Int64) throws {
        try d.withUnsafeBytes { p in
            var done = 0
            while done < p.count {
                let n = pwrite(fd, p.baseAddress! + done, p.count - done, offset + Int64(done))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw MDError("Write failed: \(String(cString: strerror(errno)))") }
                done += n
            }
        }
    }

    public func copy(_ r: BlockReader, to offset: Int64, progress: ((Int64) -> Void)? = nil) throws {
        let step = 1 << 20
        var pos: Int64 = 0
        while pos < r.size {
            try Task.checkCancellation()
            let d = try autoreleasepool { try r.read(pos, step) }
            guard !d.isEmpty else { throw MDError("Image ended early") }
            if !d.isAllZero { try write(d, at: offset + pos) }
            pos += Int64(d.count)
            progress?(Int64(d.count))
        }
    }

    public static func copy(_ r: BlockReader, to url: URL) throws {
        try SparseFileWriter(url, size: r.size).copy(r, to: 0)
    }
}
