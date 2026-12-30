import Foundation

/// Blocking Unix-domain stream socket. Reads belong to one thread; writes are serialized.
final class UnixSocket: @unchecked Sendable {
    private let fd: Int32
    private let writeLock = NSLock()

    init(path: String) throws {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MDError("Can't create a socket") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8), cap = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < cap else { close(fd); throw MDError("Socket path is too long") }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard r == 0 else { let e = errno; close(fd); throw MDError("Can't connect: \(String(cString: strerror(e)))") }
    }
    deinit { close(fd) }

    /// Unblocks any pending read.
    func shut() { shutdown(fd, SHUT_RDWR) }

    func read(exactly n: Int) throws -> Data {
        var d = Data(count: n), done = 0
        try d.withUnsafeMutableBytes { p in
            while done < n {
                let r = Darwin.read(fd, p.baseAddress! + done, n - done)
                if r < 0 && errno == EINTR { continue }
                guard r > 0 else { throw MDError("Connection closed") }
                done += r
            }
        }
        return d
    }

    func readSome() throws -> Data {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let r = Darwin.read(fd, &buf, buf.count)
            if r < 0 && errno == EINTR { continue }
            guard r > 0 else { throw MDError("Connection closed") }
            return Data(buf[0..<r])
        }
    }

    func write(_ d: Data) throws {
        writeLock.lock(); defer { writeLock.unlock() }
        try d.withUnsafeBytes { p in
            var done = 0
            while done < p.count {
                let r = Darwin.write(fd, p.baseAddress! + done, p.count - done)
                if r < 0 && errno == EINTR { continue }
                guard r > 0 else { throw MDError("Connection closed") }
                done += r
            }
        }
    }
}

/// QEMU's JSON control channel.
final class QMPClient: @unchecked Sendable {
    private let sock: UnixSocket
    private let lock = NSLock()
    private var waiting: [Int: CheckedContinuation<Void, Error>] = [:]
    private var next = 0
    private var closed = false

    init(path: String) throws {
        sock = try UnixSocket(path: path)
        Thread.detachNewThread { [weak self, sock] in
            var buf = Data()
            while let d = try? sock.readSome() {
                buf.append(d)
                while let i = buf.firstIndex(of: 10) {
                    self?.handle(Data(buf[buf.startIndex..<i]))
                    buf.removeSubrange(buf.startIndex...i)
                }
            }
            self?.failAll()
        }
    }
    func close() { sock.shut() }

    private func handle(_ line: Data) {
        guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = o["id"] as? Int else { return }
        guard let c = lock.withLock({ waiting.removeValue(forKey: id) }) else { return }
        if let e = o["error"] as? [String: Any] { c.resume(throwing: MDError("QEMU: \(e["desc"] as? String ?? "command failed")")) }
        else { c.resume() }
    }
    private func failAll() {
        let all = lock.withLock { closed = true; defer { waiting = [:] }; return Array(waiting.values) }
        all.forEach { $0.resume(throwing: MDError("QEMU closed its control connection")) }
    }

    private func encode(_ cmd: String, _ args: [String: Any]?, id: Int?) throws -> Data {
        var o: [String: Any] = ["execute": cmd]
        if let args { o["arguments"] = args }
        if let id { o["id"] = id }
        return try JSONSerialization.data(withJSONObject: o) + Data([10])
    }

    func run(_ cmd: String, _ args: [String: Any]? = nil) async throws {
        let id = lock.withLock { next += 1; return next }
        let data = try encode(cmd, args, id: id)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let open = lock.withLock { if !closed { waiting[id] = c }; return !closed }
            guard open else { c.resume(throwing: MDError("QEMU isn't running")); return }
            do { try sock.write(data) } catch {
                lock.withLock { waiting.removeValue(forKey: id) }?.resume(throwing: error)
            }
        }
    }
    /// For input, where waiting for an answer would only add latency.
    func post(_ cmd: String, _ args: [String: Any]) {
        if let d = try? encode(cmd, args, id: nil) { try? sock.write(d) }
    }
}

/// Minimal RFB (VNC) client: raw encoding, no authentication, private Unix socket.
final class RFBClient: @unchecked Sendable {
    private let sock: UnixSocket
    let framebuffer: Framebuffer

    init(path: String, framebuffer: Framebuffer) throws {
        sock = try UnixSocket(path: path)
        self.framebuffer = framebuffer
    }
    func close() { sock.shut() }

    func start(onResize: @escaping @Sendable () -> Void, onEnd: @escaping @Sendable (String) -> Void) {
        Thread.detachNewThread { [self] in
            do {
                try handshake(); onResize()
                while true { try message(onResize) }
            } catch { onEnd(error.localizedDescription) }
        }
    }

    private func handshake() throws {
        guard try sock.read(exactly: 12).hasMagic("RFB 003.") else { throw MDError("Unexpected display protocol") }
        try sock.write(Data("RFB 003.008\n".utf8))
        let n = Int(try sock.read(exactly: 1)[0])
        guard n > 0, try sock.read(exactly: n).contains(1) else { throw MDError("QEMU's display asked for a password") }
        try sock.write(Data([1]))
        guard try sock.read(exactly: 4).isAllZero else { throw MDError("QEMU's display refused the connection") }
        try sock.write(Data([1]))
        let s = try sock.read(exactly: 24)
        _ = try sock.read(exactly: Int(try s.be(20, as: UInt32.self)))
        try resize(Int(try s.be(0, as: UInt16.self)), Int(try s.be(2, as: UInt16.self)))
        // 32-bit little-endian xRGB, which is BGRA in memory.
        try sock.write(Data([0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0]))
        // Raw, and DesktopSize (-223).
        try sock.write(Data([2, 0, 0, 2, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0x21]))
        try request(incremental: false)
    }
    private func resize(_ w: Int, _ h: Int) throws {
        guard w > 0, h > 0, w <= 8192, h <= 8192 else { throw MDError("QEMU reported an invalid display size") }
        framebuffer.resize(w, h)
    }
    private func request(incremental: Bool) throws {
        let (w, h) = framebuffer.size
        try sock.write(Data([3, incremental ? 1 : 0, 0, 0, 0, 0, UInt8(w >> 8), UInt8(w & 255), UInt8(h >> 8), UInt8(h & 255)]))
    }
    private func message(_ onResize: () -> Void) throws {
        switch try sock.read(exactly: 1)[0] {
        case 0:
            let n = Int(try sock.read(exactly: 3).be(1, as: UInt16.self))
            var resized = false
            for _ in 0..<n {
                let h = try sock.read(exactly: 12)
                let v = try (0..<4).map { Int(try h.be($0 * 2, as: UInt16.self)) }
                switch try h.be(8, as: Int32.self) {
                case 0:
                    guard v[2] * v[3] > 0 else { continue }
                    framebuffer.update(.init(x: v[0], y: v[1], width: v[2], height: v[3]), try sock.read(exactly: v[2] * v[3] * 4))
                case -223: try resize(v[2], v[3]); resized = true; onResize()
                default: throw MDError("Unexpected display encoding")
                }
            }
            framebuffer.endFrame()
            try request(incremental: !resized)
        case 1:
            let n = Int(try sock.read(exactly: 5).be(3, as: UInt16.self))
            if n > 0 { _ = try sock.read(exactly: n * 6) }
        case 2: break
        case 3: _ = try sock.read(exactly: Int(try sock.read(exactly: 7).be(3, as: UInt32.self)))
        default: throw MDError("Unexpected display message")
        }
    }
}
