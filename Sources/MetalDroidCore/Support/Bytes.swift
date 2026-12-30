import Foundation

public struct MDError: LocalizedError, Equatable, Sendable {
    public let message: String
    public init(_ m: String) { message = m }
    public var errorDescription: String? { message }
}

extension Data {
    /// Little/big-endian reads relative to the start of this Data. Out-of-range reads throw.
    func le<T: FixedWidthInteger>(_ off: Int, as: T.Type = T.self) throws -> T {
        T(littleEndian: try raw(off))
    }
    func be<T: FixedWidthInteger>(_ off: Int, as: T.Type = T.self) throws -> T {
        T(bigEndian: try raw(off))
    }
    private func raw<T: FixedWidthInteger>(_ off: Int) throws -> T {
        let size = MemoryLayout<T>.size
        guard off >= 0, off <= count - size else { throw MDError("Image header is truncated") }
        var v: T = 0
        _ = Swift.withUnsafeMutableBytes(of: &v) { copyBytes(to: $0, from: startIndex + off ..< startIndex + off + size) }
        return v
    }
    func sub(_ off: Int, _ len: Int) throws -> Data {
        guard off >= 0, len >= 0, off <= count, len <= count - off else { throw MDError("Image header is truncated") }
        return Data(self[startIndex + off ..< startIndex + off + len])
    }
    func hasMagic(_ s: String, at off: Int = 0) -> Bool { hasBytes(Array(s.utf8), at: off) }
    func hasBytes(_ b: [UInt8], at off: Int = 0) -> Bool {
        off >= 0 && count >= off + b.count && self[startIndex + off ..< startIndex + off + b.count].elementsEqual(b)
    }
    func cString(_ off: Int, _ max: Int) throws -> String {
        String(decoding: try sub(off, max).prefix { $0 != 0 }, as: UTF8.self)
    }
    mutating func put<T: FixedWidthInteger>(_ v: T) {
        Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) }
    }
    mutating func putPadded(_ s: String, _ size: Int) {
        let b = Data(s.utf8.prefix(size))
        append(b); append(Data(count: size - b.count))
    }
    mutating func pad(to alignment: Int) {
        let r = count % alignment
        if r != 0 { append(Data(count: alignment - r)) }
    }
    var isAllZero: Bool {
        withUnsafeBytes { p in
            guard let b = p.baseAddress, p.count > 0 else { return true }
            return b.load(as: UInt8.self) == 0 && memcmp(b, b + 1, p.count - 1) == 0
        }
    }
}

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i in
        (0..<8).reduce(UInt32(i)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    }
    static func of(_ d: Data) -> UInt32 {
        ~d.reduce(0xFFFF_FFFF) { table[Int(UInt8(truncatingIfNeeded: $0) ^ $1)] ^ ($0 >> 8) }
    }
}

func alignUp<T: BinaryInteger>(_ v: T, _ a: T) -> T { (v + a - 1) / a * a }

public func formatBytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}
