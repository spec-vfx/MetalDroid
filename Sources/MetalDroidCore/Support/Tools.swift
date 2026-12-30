import Foundation

public enum Tool: String, CaseIterable, Identifiable, Sendable {
    case qemu = "qemu-system-aarch64", qemuImg = "qemu-img", adb, lpunpack
    public var id: String { rawValue }

    public var purpose: String {
        switch self {
        case .qemu: "Runs VMs that use the QEMU backend"
        case .qemuImg: "Converts QCOW2 disks for Virtualization.framework"
        case .adb: "Shell, Logcat, navigation buttons and boot detection"
        case .lpunpack: "Optional. MetalDroid reads super images itself"
        }
    }
    public var isRequired: Bool { self == .qemu || self == .adb }
    /// nil when Homebrew has no formula for it.
    public var installCommand: String? {
        switch self {
        case .qemu, .qemuImg: "brew install qemu"
        case .adb: "brew install --cask android-platform-tools"
        case .lpunpack: nil
        }
    }
}

public struct ToolLocator: Sendable {
    public var overrides: [String: String]
    public var directories: [String]
    /// Lets Android draw on the Mac's GPU. nil without the Android Emulator or MetalDroid's QEMU build.
    public var engine: GPUEngine?

    /// Apps opened from Finder get a bare PATH, so the usual install locations are added.
    public init(overrides: [String: String] = [:], path: String? = ProcessInfo.processInfo.environment["PATH"]) {
        self.overrides = overrides
        let home = NSHomeDirectory()
        engine = GPUEngine.locate()
        directories = (path ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/Library/Android/sdk/platform-tools", AndroidTools.folder().path + "/platform-tools"]
    }

    public func locate(_ t: Tool) -> URL? {
        let fm = FileManager.default
        if let o = overrides[t.rawValue], !o.isEmpty {
            return fm.isExecutableFile(atPath: o) ? URL(fileURLWithPath: o) : nil
        }
        return directories.lazy.map { "\($0)/\(t.rawValue)" }.first { fm.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) } ?? Self.bundled(t)
    }
    /// The copies inside MetalDroid.app.
    public static func bundled(_ t: Tool, in app: URL = Bundle.main.bundleURL) -> URL? {
        let name: String? = switch t { case .qemu: "metaldroid-qemu"; case .qemuImg: "qemu-img"; default: nil }
        guard let u = name.map({ app.appendingPathComponent("Contents/Helpers/\($0)") }), FileManager.default.isExecutableFile(atPath: u.path) else { return nil }
        return u
    }

    public func require(_ t: Tool) throws -> URL {
        if let u = locate(t) { return u }
        throw MDError("\(t.rawValue) isn't installed." + (t.installCommand.map { " Install it with: \($0)" } ?? ""))
    }
}

public struct ProcessResult: Sendable {
    public let status: Int32, output: Data, error: Data
    public var text: String { String(decoding: output, as: UTF8.self) }
    public var errorText: String { String(decoding: error, as: UTF8.self) }
}

public enum ProcessRunner {
    /// Runs to completion. Cancelling the task or reaching the timeout terminates the process.
    public static func run(_ exe: URL, _ args: [String], timeout: TimeInterval? = 30,
                           outputTo file: URL? = nil) async throws -> ProcessResult {
        let p = Process()
        p.executableURL = exe; p.arguments = args
        p.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        if let file {
            guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
                throw MDError("Can't create \(file.lastPathComponent)")
            }
            p.standardOutput = try FileHandle(forWritingTo: file)
        } else { p.standardOutput = out }
        p.standardError = err
        // waitUntilExit() can miss the exit when called off the main thread, and then never returns.
        let (exits, exited) = AsyncStream<Void>.makeStream()
        p.terminationHandler = { _ in exited.finish() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try p.run()
            if let timeout {
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
            }
            async let o: Data = file == nil ? drain(out) : Data()
            async let e = drain(err)
            let (od, ed) = await (o, e)
            // Unstructured, so cancelling this task still waits for the process to be gone.
            await Task { for await _ in exits {} }.value
            try Task.checkCancellation()
            return ProcessResult(status: p.terminationStatus, output: od, error: ed)
        } onCancel: { if p.isRunning { p.terminate() } }
    }

    private static func drain(_ p: Pipe) async -> Data {
        await withCheckedContinuation { c in
            DispatchQueue.global().async { c.resume(returning: (try? p.fileHandleForReading.readToEnd()) ?? Data()) }
        }
    }

    /// Reads at most `limit` bytes of stdout, then stops the process.
    static func prefix(_ exe: URL, _ args: [String], limit: Int) throws -> Data {
        let p = Process(), out = Pipe()
        p.executableURL = exe; p.arguments = args
        p.standardInput = FileHandle.nullDevice; p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        var d = Data()
        while d.count < limit, let c = try out.fileHandleForReading.read(upToCount: min(1 << 20, limit - d.count)), !c.isEmpty {
            d.append(c)
        }
        try? out.fileHandleForReading.close()
        p.terminate()
        return d
    }
}

/// Splits a byte stream into lines. Not thread-safe; feed it from one queue.
public final class LineSplitter {
    private var buffer = Data()
    private let emit: (String) -> Void
    public init(_ emit: @escaping (String) -> Void) { self.emit = emit }

    public func feed(_ d: Data) {
        buffer.append(d)
        while let i = buffer.firstIndex(of: 10) {
            line(buffer[buffer.startIndex..<i])
            buffer.removeSubrange(buffer.startIndex...i)
        }
        // Prompts and binary noise may never send a newline.
        if buffer.count > 16384 { flush() }
    }
    public func flush() {
        if !buffer.isEmpty { line(buffer) }
        buffer.removeAll()
    }
    private func line(_ d: Data) {
        let clean = String(decoding: d, as: UTF8.self)
            .replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\r\0"))
        emit(clean)
    }
}
