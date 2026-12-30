import AppKit
import MetalDroidCore
import MetalDroidRender
import SwiftUI

struct LogLine: Identifiable {
    let id: Int, source: LogSource, text: String, severity: LogSeverity
}

/// One VM's live state. State only changes on evidence: "Running" needs Android's own boot-completed flag.
@MainActor @Observable
final class VMSession {
    private(set) var state = VMState.stopped
    private(set) var lines: [LogLine] = []
    private(set) var display = DisplaySource.none
    /// Bumped when `display` or its size changes.
    private(set) var displayVersion = 0
    private(set) var adbConnected = false
    private(set) var stopRequested = false
    private(set) var preparing = false
    /// The guest has drawn something, so there's no need to cover its screen.
    private(set) var hasPicture = false
    /// How far Android has turned its picture, in quarter turns counterclockwise.
    private(set) var turns = 0
    /// The last thing this VM showed, for the home screen.
    private(set) var preview: NSImage?
    /// Android's log is only fetched while someone looks at it.
    var logsOpen = false { didSet { if logsOpen, let adb { startLogcat(adb) } else if !logsOpen { logcat?.terminate(); logcat = nil } } }
    var error: String?
    /// The profile as booted; later edits wait for the next boot.
    private(set) var profile: VMProfile
    @ObservationIgnored let stats = FrameStats()

    @ObservationIgnored private var backend: (any VMBackend)?
    @ObservationIgnored private var adb: ADBClient?
    @ObservationIgnored private var logcat: Process?
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var boot: Task<Void, Never>?
    @ObservationIgnored private var pending: [LogLine] = []
    @ObservationIgnored private var flushScheduled = false
    @ObservationIgnored private var nextLine = 0
    @ObservationIgnored private var stateBeforePause = VMState.booting
    @ObservationIgnored private var turnChecks: Task<Void, Never>?
    @ObservationIgnored private let previewFile: URL?
    @ObservationIgnored var lineLimit = 5000

    init(profile: VMProfile, directory: URL?) {
        self.profile = profile
        previewFile = directory?.appendingPathComponent("preview.jpg")
        preview = previewFile.flatMap { try? Data(contentsOf: $0) }.flatMap(NSImage.init(data:))
    }
    var isActive: Bool { state != .stopped }

    // MARK: Lifecycle

    func start(_ p: VMProfile, directory: URL, tools: ToolLocator) {
        guard state == .stopped else { return }
        profile = p; state = .booting; error = nil; stopRequested = false; preparing = true; hasPicture = false; turns = 0
        lines = []; pending = []
        let planner = BootPlanner(tools: tools)
        boot = Task {
            do {
                let log: @Sendable (String) -> Void = { l in Task { @MainActor in self.append(.host, l) } }
                let work = Task.detached { try await planner.prepare(p, in: directory, log: log) }
                let prepared = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
                let b: any VMBackend = p.backend == .qemu ? QEMUHvfBackend(tools: tools) : VirtualizationFrameworkBackend()
                backend = b
                tasks.append(Task { for await e in b.events { self.handle(e) } })
                try await b.start(prepared, profile: p)
                preparing = false
                display = b.display; displayVersion += 1
                tasks.append(Task { await self.watchPicture() })
                if p.peripherals.adbEnabled, let exe = tools.locate(.adb) { tasks.append(Task { await self.watchADB(exe) }) }
                else { append(.host, "ADB is off or not installed, so the status will stay at Booting even once Android is up.") }
            } catch {
                finish(error is CancellationError ? nil : error.localizedDescription)
            }
        }
    }

    private func handle(_ e: VMEvent) {
        switch e {
        case .log(let s, let l): append(s, l)
        case .ended(let reason): finish(reason)
        case .displayChanged: if let b = backend { display = b.display; displayVersion += 1 }
        }
    }

    private func finish(_ reason: String?) {
        guard state != .stopped else { return }
        // Give the last buffered output a moment to arrive before detaching.
        let old = tasks
        Task { try? await Task.sleep(for: .milliseconds(300)); old.forEach { $0.cancel() } }
        tasks = []; boot = nil; turnChecks?.cancel(); hasPicture = false; turns = 0
        logcat?.terminate(); logcat = nil
        if let adb { Task { await adb.disconnect() } }
        adb = nil; adbConnected = false; backend = nil
        display = .none; displayVersion += 1
        preparing = false; stopRequested = false; state = .stopped
        error = reason
        append(.host, reason ?? "Stopped.")
    }

    private func watchADB(_ exe: URL) async {
        while !Task.isCancelled, let b = backend {
            if let address = await b.adbAddress() {
                let c = ADBClient(executable: exe, serial: address)
                if await c.connect() {
                    if await c.bootCompleted() {
                        adb = c; adbConnected = true
                        append(.host, "Android reports sys.boot_completed=1 at \(address).")
                        if state == .booting { state = .running } else if state == .paused { stateBeforePause = .running }
                        if logsOpen { startLogcat(c) }
                        for line in await c.adaptGuest(quiet: !profile.boot.detailedLog) { append(.host, line) }
                        await checkTurn()
                        try? await Task.sleep(for: .seconds(9))
                        savePreview()
                        return
                    }
                    if logsOpen { startLogcat(c) }
                }
            }
            try? await Task.sleep(for: .milliseconds(400))
        }
    }
    private func startLogcat(_ c: ADBClient) {
        guard logcat?.isRunning != true else { return }
        logcat = try? c.logcat { l in Task { @MainActor in self.append(.logcat, l) } }
    }

    /// Waits for the first frame that isn't plain black.
    private func watchPicture() async {
        while !Task.isCancelled, !hasPicture {
            if case .framebuffer(let fb) = display {
                hasPicture = await Task.detached { fb.snapshot().map { !Self.isBlank($0.data) } ?? false }.value
            } else if case .none = display {} else { hasPicture = true }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }
    nonisolated private static func isBlank(_ d: Data) -> Bool {
        d.withUnsafeBytes { p in
            for i in stride(from: 0, to: p.count - 3, by: 4 * 997) where p[i] > 24 || p[i + 1] > 24 || p[i + 2] > 24 { return false }
            return true
        }
    }
    func savePreview() {
        guard case .framebuffer(let fb) = display, turns == 0, let previewFile else { return }
        Task {
            let jpeg = await Task.detached(priority: .utility) { () -> Data? in
                guard let s = fb.snapshot(), !Self.isBlank(s.data), let full = try? Self.image(s.data, s.width, s.height) else { return nil }
                let w = 640, h = w * s.height / s.width
                guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else { return nil }
                c.interpolationQuality = .high
                c.draw(full, in: CGRect(x: 0, y: 0, width: w, height: h))
                guard let small = c.makeImage(), let d = NSBitmapImageRep(cgImage: small).representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else { return nil }
                try? d.write(to: previewFile, options: .atomic)
                return d
            }.value
            if let jpeg { preview = NSImage(data: jpeg) }
        }
    }

    private func checkTurn() async { if let t = await adb?.rotation(), t != turns { turns = t } }
    /// Apps turn the screen shortly after a tap, so that's when to look. Asking all the time would cost speed.
    private func checkTurnSoon() {
        guard adb != nil else { return }
        turnChecks?.cancel()
        turnChecks = Task {
            for wait in [600, 1600] {
                try? await Task.sleep(for: .milliseconds(wait))
                if Task.isCancelled { return }
                await checkTurn()
            }
        }
    }

    func togglePause() {
        perform {
            if self.state == .paused { try await self.backend?.resume(); self.state = self.stateBeforePause }
            else { try await self.backend?.pause(); self.stateBeforePause = self.state; self.state = .paused }
        }
    }

    /// A paused guest can't react to a shutdown request.
    var stopIsForced: Bool { stopRequested || state == .paused }

    func stop() {
        if preparing { boot?.cancel(); return }
        if stopIsForced { forceStop(); return }
        savePreview()
        stopRequested = true
        append(.host, "Asked the guest to shut down.")
        perform {
            // Android ignores ACPI power buttons beyond showing a menu, so prefer its own command.
            if let adb = self.adb { try await adb.shell("reboot -p", timeout: 10) } else { try await self.backend?.requestStop() }
        }
    }
    func forceStop() {
        if preparing { boot?.cancel() }
        let b = backend
        Task { await b?.forceStop() }
    }
    func terminateForQuit() {
        logcat?.terminate()
        (backend as? QEMUHvfBackend)?.terminateNow()
    }

    // MARK: Input and tools

    func press(_ k: GuestKey) {
        if backend?.send(key: k) == true { return }
        withADB { try await $0.key(k) }
    }
    func rotate() { withADB { try await $0.rotate(); self.checkTurnSoon() } }
    func pasteClipboard() {
        guard let s = NSPasteboard.general.string(forType: .string), !s.isEmpty else { return }
        withADB { try await $0.type(s) }
    }
    func touch(_ t: [TouchPoint]) {
        backend?.send(touches: t)
        if t.contains(where: { $0.phase == .ended }) { checkTurnSoon() }
    }
    func key(_ q: String, _ down: Bool) { backend?.send(qcode: q, down: down) }

    func screenshot() {
        let name = "MetalDroid \(Date().formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.omitted))).png"
        perform {
            let png: Data
            if case .framebuffer(let fb) = self.display, let s = fb.snapshot() { png = try Self.png(s.data, s.width, s.height) }
            else if let adb = self.adb { png = try await adb.screenshot() }
            else { throw MDError("Screenshots on this backend need a working ADB connection.") }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = name; panel.allowedContentTypes = [.png]
            if panel.runModal() == .OK, let u = panel.url { try png.write(to: u) }
        }
    }
    private static func png(_ d: Data, _ w: Int, _ h: Int) throws -> Data {
        guard let png = NSBitmapImageRep(cgImage: try image(d, w, h)).representation(using: .png, properties: [:]) else { throw MDError("Can't encode the screenshot") }
        return png
    }
    nonisolated private static func image(_ d: Data, _ w: Int, _ h: Int) throws -> CGImage {
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue).union(.byteOrder32Little)
        guard let p = CGDataProvider(data: d as CFData),
              let i = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info, provider: p, decode: nil,
                              shouldInterpolate: false, intent: .defaultIntent) else { throw MDError("Can't read the screen") }
        return i
    }

    func runShell(_ cmd: String) {
        append(.adb, "$ \(cmd)")
        withADB { c in
            let r = try await c.shell(cmd, timeout: 60)
            for l in (r.text + r.errorText).split(whereSeparator: \.isNewline) { self.append(.adb, String(l)) }
            if r.status != 0 { self.append(.adb, "exit code \(r.status)") }
        }
    }
    /// Command for an interactive shell in Terminal.
    var shellCommand: String? { adb.map { QEMUCommand.shell($0.executable.path, ["-s", $0.serial, "shell"]) } }

    private func withADB(_ f: @escaping (ADBClient) async throws -> Void) {
        perform {
            guard let adb = self.adb else { throw MDError("ADB isn't connected yet. It connects once Android has booted.") }
            try await f(adb)
        }
    }
    private func perform(_ f: @escaping () async throws -> Void) {
        Task { do { try await f() } catch { self.append(.host, "Error: \(error.localizedDescription)"); self.error = error.localizedDescription } }
    }

    // MARK: Log

    /// Batches lines so a chatty kernel can't flood SwiftUI.
    func append(_ s: LogSource, _ text: String) {
        pending.append(.init(id: nextLine, source: s, text: text, severity: .classify(text, source: s)))
        nextLine += 1
        guard !flushScheduled else { return }
        flushScheduled = true
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            lines.append(contentsOf: pending)
            // Each source has its own limit, so Android's chatter can't push out the few lines that matter.
            for s in Set(pending.map(\.source)) {
                var extra = lines.reduce(0) { $0 + ($1.source == s ? 1 : 0) } - lineLimit
                if extra > 0 { lines.removeAll { if extra > 0, $0.source == s { extra -= 1; return true }; return false } }
            }
            pending = []; flushScheduled = false
        }
    }
    func clearLog(_ s: LogSource) { lines.removeAll { $0.source == s } }
}
