import Foundation
import Virtualization

public enum VMState: String, Sendable {
    case stopped = "Stopped", booting = "Booting", running = "Running", paused = "Paused"
}

public enum LogSource: String, CaseIterable, Sendable { case serial = "Serial", host = "Host", logcat = "Logcat", adb = "ADB" }

public enum LogSeverity: Int, Sendable {
    case normal, warning, error

    public static func classify(_ line: String, source: LogSource) -> LogSeverity {
        if source == .logcat {
            // threadtime format: date time pid tid LEVEL tag: message
            let f = line.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true)
            guard f.count >= 5 else { return .normal }
            return f[4] == "E" || f[4] == "F" ? .error : f[4] == "W" ? .warning : .normal
        }
        let l = line.lowercased()
        if ["error", "panic", "fatal", "failed", "unable to", "denied", "not found"].contains(where: l.contains) { return .error }
        return l.contains("warn") ? .warning : .normal
    }
}

public enum VMEvent: Sendable {
    case log(LogSource, String)
    /// The VM process or guest ended; nil means a clean shutdown.
    case ended(String?)
    case displayChanged
}

public enum GuestKey: Sendable { case home, back, recents, power, volumeUp, volumeDown }

public struct TouchPoint: Sendable, Equatable {
    public enum Phase: Sendable { case began, moved, ended }
    /// Normalized 0...1 from the top-left.
    public var slot: Int, x: Double, y: Double, phase: Phase
    public init(slot: Int, x: Double, y: Double, phase: Phase) {
        self.slot = slot; self.x = min(1, max(0, x)); self.y = min(1, max(0, y)); self.phase = phase
    }
}

public enum DisplaySource {
    case none
    case framebuffer(Framebuffer)
    /// Apple draws and handles input itself through VZVirtualMachineView.
    case virtualMachine(VZVirtualMachine)
    /// QEMU opened its own window, because its GL output can't be shared with another process.
    case externalWindow
}

@MainActor
public protocol VMBackend: AnyObject {
    var kind: BackendKind { get }
    var events: AsyncStream<VMEvent> { get }
    var display: DisplaySource { get }
    /// Host address adb should connect to, once known.
    func adbAddress() async -> String?
    func start(_ boot: PreparedBoot, profile: VMProfile) async throws
    func pause() async throws
    func resume() async throws
    /// Asks the guest to shut down.
    func requestStop() async throws
    func forceStop() async
    /// Returns false if the backend has no such key; callers then use adb.
    func send(key: GuestKey) -> Bool
    func send(touches: [TouchPoint])
    func send(qcode: String, down: Bool)
}

/// Latest guest frame in BGRA, shared between a producer thread and the renderer.
public final class Framebuffer: @unchecked Sendable {
    public struct Rect: Equatable {
        public var x, y, width, height: Int
        public init(x: Int, y: Int, width: Int, height: Int) { self.x = x; self.y = y; self.width = width; self.height = height }
    }
    private let lock = NSLock()
    private var pixels = Data()
    private var dirty: Rect?
    public private(set) var width = 0
    public private(set) var height = 0
    private var frames: UInt64 = 0

    /// Set when frames arrive through shared memory. The rest of this class then only reports on it.
    public let ring: FrameRing?

    public init(ring: FrameRing? = nil) { self.ring = ring }

    public var size: (width: Int, height: Int) { lock.withLock { (width, height) } }
    /// Number of guest updates received so far.
    public var frameCount: UInt64 { ring?.sequence ?? lock.withLock { frames } }
    /// Records the size of a shared frame, which is what touch positions are measured against.
    public func noteSize(_ w: Int, _ h: Int) { lock.withLock { width = w; height = h } }

    public func resize(_ w: Int, _ h: Int) {
        lock.withLock {
            width = w; height = h
            pixels = Data(count: w * h * 4)
            dirty = Rect(x: 0, y: 0, width: w, height: h)
        }
    }

    /// `data` is tightly packed BGRA for the rect.
    public func update(_ r: Rect, _ data: Data) {
        lock.withLock {
            guard r.x >= 0, r.y >= 0, r.width > 0, r.height > 0, r.x + r.width <= width, r.y + r.height <= height,
                  data.count == r.width * r.height * 4 else { return }
            let stride = width * 4
            pixels.withUnsafeMutableBytes { dst in
                data.withUnsafeBytes { src in
                    for row in 0..<r.height {
                        memcpy(dst.baseAddress! + (r.y + row) * stride + r.x * 4,
                               src.baseAddress! + row * r.width * 4, r.width * 4)
                    }
                }
            }
            if let d = dirty {
                let x = min(d.x, r.x), y = min(d.y, r.y)
                dirty = Rect(x: x, y: y, width: max(d.x + d.width, r.x + r.width) - x,
                             height: max(d.y + d.height, r.y + r.height) - y)
            } else { dirty = r }
        }
    }

    public func endFrame() { lock.withLock { frames += 1 } }
    public func markAllDirty() { lock.withLock { dirty = Rect(x: 0, y: 0, width: width, height: height) } }

    /// Calls `body` with the changed area, if any, while holding the lock.
    public func consumeDirty(_ body: (_ base: UnsafeRawPointer, _ stride: Int, _ rect: Rect) -> Void) {
        lock.withLock {
            guard let d = dirty, !pixels.isEmpty else { return }
            dirty = nil
            pixels.withUnsafeBytes { body($0.baseAddress!, width * 4, d) }
        }
    }

    public func snapshot() -> (data: Data, width: Int, height: Int)? {
        if let ring {
            guard let f = ring.acquire() else { return nil }
            var d = Data(bytes: ring.base + f.offset, count: f.stride * f.height)
            if f.rgba { for i in stride(from: 0, to: d.count, by: 4) { d.swapAt(i, i + 2) } }
            return (d, f.width, f.height)
        }
        return lock.withLock { pixels.isEmpty ? nil : (Data(pixels), width, height) }
    }
}
