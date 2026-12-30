import Foundation

/// Answers Cuttlefish's sensor service, which waits forever for a host and holds up the whole boot.
/// Reports a phone standing still and upright: the readings are fixed, not taken from the Mac.
///
/// Each message is a little-endian header (command in 31 bits, response flag in the top bit, payload size) and text.
final class SensorHost: @unchecked Sendable {
    /// Goldfish sensor IDs, which are also bits in the mask.
    static let readings: [(id: Int, report: String)] = [
        (0, "acceleration:0:9.81:0"), (1, "gyroscope:0:0:0"), (2, "magnetic:0:22:-42"), (6, "light:150"), (7, "pressure:1013.25"),
    ]
    static var mask: Int { readings.reduce(0) { $0 | 1 << $1.id } }

    private let control: UnixSocket, data: UnixSocket
    private let lock = NSLock()
    private var active = false, closed = false

    init(control: UnixSocket, data: UnixSocket) {
        self.control = control; self.data = data
        Thread.detachNewThread { [self] in
            while let text = try? Self.receive(control) {
                guard text.hasPrefix("list-sensors") else { continue }  // Rate and on/off requests need no reply.
                guard (try? control.write(Self.message("\(Self.mask)\n"))) != nil else { break }
                lock.withLock { active = true }
            }
            close()
        }
        Thread.detachNewThread { [self] in
            while !lock.withLock({ closed }) {
                if lock.withLock({ active }) {
                    for r in Self.readings where (try? data.write(Self.message(r.report + "\n"))) == nil { return }
                }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    func close() {
        lock.withLock { closed = true }
        control.shut(); data.shut()
    }

    static func message(_ text: String) -> Data {
        var d = Data()
        for v in [UInt32(2) | 1 << 31, UInt32(text.utf8.count)] { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        return d + Data(text.utf8)
    }

    private static func receive(_ s: UnixSocket) throws -> String {
        let size = [UInt8](try s.read(exactly: 8))[4...].reversed().reduce(0) { $0 << 8 | Int($1) }
        guard size <= 4096 else { throw MDError("Bad sensor message") }
        return size == 0 ? "" : String(decoding: try s.read(exactly: size), as: UTF8.self)
    }
}
