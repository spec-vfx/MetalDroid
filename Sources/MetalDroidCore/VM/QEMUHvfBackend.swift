import Foundation

@MainActor
public final class QEMUHvfBackend: VMBackend {
    public let kind = BackendKind.qemu
    public let events: AsyncStream<VMEvent>
    public private(set) var display = DisplaySource.none

    private let emit: AsyncStream<VMEvent>.Continuation
    private let tools: ToolLocator
    private var process: Process?
    private var qmp: QMPClient?
    private var rfb: RFBClient?
    private var logcat: UnixSocket?
    private var sensors: SensorHost?
    private var socketDir: URL?
    private var adb: String?
    private var multitouch = false
    private var stopping = false

    public init(tools: ToolLocator) {
        self.tools = tools
        (events, emit) = AsyncStream.makeStream()
    }

    public func start(_ boot: PreparedBoot, profile: VMProfile) async throws {
        await endLeftover(profile.id, boot.directory)
        var p = profile.resolved(with: tools.engine)
        let engine = p.boot.renderer == .gpu ? tools.engine : nil
        let exe = try engine?.qemu ?? tools.require(.qemu)
        if profile.boot.renderer == .gpu, engine == nil {
            emit.yield(.log(.host, "Warning: The Mac GPU renderer needs Google's Android Emulator and MetalDroid's QEMU build. Drawing on the CPU instead."))
        }
        let caps = try await QEMUCapabilities.probe(exe)
        emit.yield(.log(.host, caps.version))
        if p.peripherals.adbEnabled, p.peripherals.network == .nat {
            let wanted = p.peripherals.adbPort
            guard let port = stride(from: wanted, to: min(65536, wanted + 200), by: 2).first(where: Self.portIsFree) else {
                throw MDError("Port \(wanted) and the ones after it are in use. Choose another ADB port in Settings.")
            }
            if port != wanted { emit.yield(.log(.host, "Port \(wanted) is in use, so ADB is on \(port) this time.")) }
            p.peripherals.adbPort = port
            adb = "127.0.0.1:\(p.peripherals.adbPort)"
        }
        // Unix socket paths are limited to 103 bytes, which rules out Application Support.
        let dir = URL(fileURLWithPath: "/tmp/metaldroid-\(getuid())-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        socketDir = dir
        do {
            let sockets = QEMUCommand.Sockets(qmp: dir.appendingPathComponent("qmp").path, vnc: dir.appendingPathComponent("vnc").path,
                                              consoles: dir.appendingPathComponent("hvc").path)
            let ring = try engine.map { _ in try FrameRing(width: p.screen.width, height: p.screen.height) }
            let cmd = try QEMUCommand.build(p, boot, caps: caps, sockets: sockets,
                                            firmware: boot.mode == .efi ? try firmware(tools.require(.qemu), boot.directory) : nil, frames: ring?.name)
            cmd.warnings.forEach { emit.yield(.log(.host, "Warning: \($0)")) }
            emit.yield(.log(.host, QEMUCommand.shell(exe.path, cmd.arguments)))
            multitouch = cmd.arguments.contains("virtio-multitouch-pci")
            try launch(exe, cmd.arguments, environment: engine?.environment(for: p.screen) ?? [:])
            qmp = try await connect { try QMPClient(path: sockets.qmp) }
            try await qmp?.run("qmp_capabilities")
            ring?.unlink()
            if let port = boot.logcatConsole {
                let sock = try await connect { try UnixSocket(path: sockets.console(port)) }
                logcat = sock
                Thread.detachNewThread { [emit] in
                    let split = LineSplitter { emit.yield(.log(.logcat, $0)) }
                    while let d = try? sock.readSome() { split.feed(d) }
                    split.flush()
                }
            }
            if let ports = boot.sensorConsoles {
                sensors = SensorHost(control: try await connect { try UnixSocket(path: sockets.console(ports.control)) },
                                     data: try await connect { try UnixSocket(path: sockets.console(ports.data)) })
            }
            if let ring { display = .framebuffer(Framebuffer(ring: ring)) }
            else if cmd.usesExternalWindow { display = .externalWindow }
            else {
                let fb = Framebuffer()
                let c = try await connect { try RFBClient(path: sockets.vnc, framebuffer: fb) }
                rfb = c
                display = .framebuffer(fb)
                c.start(onResize: { [emit] in emit.yield(.displayChanged) },
                        onEnd: { [emit] in emit.yield(.log(.host, "Display: \($0)")) })
            }
            emit.yield(.displayChanged)
        } catch {
            await forceStop()
            cleanup()
            throw error
        }
    }

    /// If MetalDroid crashed, this VM's QEMU may still be running and would keep its disks locked. Only a process that
    /// has lost its parent and uses exactly this VM's folder counts.
    private func endLeftover(_ id: UUID, _ dir: URL) async {
        guard let r = try? await ProcessRunner.run(URL(fileURLWithPath: "/bin/ps"), ["-axwwo", "pid=,ppid=,command="], timeout: 5) else { return }
        for pid in Self.leftovers(r.text, id, dir) {
            emit.yield(.log(.host, "Ending this VM's QEMU from an earlier run (process \(pid))."))
            kill(pid, SIGTERM)
            for _ in 0..<100 where kill(pid, 0) == 0 { try? await Task.sleep(for: .milliseconds(50)) }
            if kill(pid, 0) == 0 { kill(pid, SIGKILL); try? await Task.sleep(for: .milliseconds(200)) }
        }
    }
    static func leftovers(_ ps: String, _ id: UUID, _ dir: URL) -> [pid_t] {
        ps.split(separator: "\n").compactMap { l in
            let f = l.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard f.count == 3, f[1] == "1", f[2].contains(" -uuid \(id.uuidString) "), f[2].contains("file=\(dir.path)/") else { return nil }
            return pid_t(f[0])
        }
    }

    private func launch(_ exe: URL, _ args: [String], environment: [String: String]) throws {
        let p = Process(), out = Pipe(), err = Pipe()
        p.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        p.executableURL = exe; p.arguments = args
        // The guest draws the screen, so its CPUs belong on the performance cores.
        p.qualityOfService = .userInteractive
        p.standardInput = FileHandle.nullDevice; p.standardOutput = out; p.standardError = err
        let emit = self.emit
        for (pipe, source) in [(out, LogSource.serial), (err, .host)] {
            let split = LineSplitter { emit.yield(.log(source, $0)) }
            pipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { split.flush(); h.readabilityHandler = nil } else { split.feed(d) }
            }
        }
        p.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus, signaled = proc.terminationReason == .uncaughtSignal
            Task { @MainActor in
                guard let self else { return }
                let clean = self.stopping || (code == 0 && !signaled)
                self.cleanup()
                emit.yield(.ended(clean ? nil : "QEMU stopped with \(signaled ? "signal" : "exit code") \(code). The console has its output."))
            }
        }
        try p.run()
        process = p
    }

    private func connect<T>(_ make: () throws -> T) async throws -> T {
        for _ in 0..<500 {
            guard process?.isRunning == true else { throw MDError("QEMU exited during startup. The console has its output.") }
            if let c = try? make() { return c }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw MDError("QEMU didn't open its control socket")
    }

    private func firmware(_ exe: URL, _ dir: URL) throws -> (URL, URL) {
        let base = exe.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
        let share = exe == ToolLocator.bundled(.qemu) ? base.appendingPathComponent("Resources/qemu") : base.appendingPathComponent("share/qemu")
        let code = share.appendingPathComponent("edk2-aarch64-code.fd")
        guard FileManager.default.fileExists(atPath: code.path) else { throw MDError("QEMU's UEFI firmware is missing from \(share.path)") }
        let vars = dir.appendingPathComponent("disks/efi-qemu.fd")
        if !FileManager.default.fileExists(atPath: vars.path) {
            _ = try SparseFileWriter(vars, size: 64 << 20)
        }
        return (code, vars)
    }

    static func portIsFree(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, 4)
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(truncatingIfNeeded: port).bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    private func cleanup() {
        rfb?.close(); qmp?.close(); logcat?.shut(); sensors?.close()
        rfb = nil; sensors = nil; logcat = nil; qmp = nil; process = nil; display = .none
        if let d = socketDir { try? FileManager.default.removeItem(at: d); socketDir = nil }
    }

    public func adbAddress() async -> String? { adb }
    public func pause() async throws { try await control().run("stop") }
    public func resume() async throws { try await control().run("cont") }
    public func requestStop() async throws { stopping = true; try await control().run("system_powerdown") }
    private func control() throws -> QMPClient {
        guard let qmp else { throw MDError("QEMU isn't running") }
        return qmp
    }

    public func forceStop() async {
        stopping = true
        guard let p = process, p.isRunning else { return }
        // "quit" flushes disk caches; the signals are for when QEMU no longer answers.
        qmp?.post("quit", [:])
        for i in 0..<50 where p.isRunning {
            if i == 25 { p.terminate() }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }

    /// For app termination, where nothing can be awaited.
    public func terminateNow() { stopping = true; process?.terminate() }

    public func send(key: GuestKey) -> Bool {
        let code: String
        switch key {
        case .home: code = "ac_home"
        case .back: code = "ac_back"
        case .power: code = "power"
        case .volumeUp: code = "volumeup"
        case .volumeDown: code = "volumedown"
        case .recents: return false
        }
        send(qcode: code, down: true); send(qcode: code, down: false)
        return true
    }

    public func send(qcode: String, down: Bool) {
        qmp?.post("input-send-event", ["events": [
            ["type": "key", "data": ["down": down, "key": ["type": "qcode", "data": qcode]]],
        ]])
    }

    public func send(touches: [TouchPoint]) {
        let ev = Self.inputEvents(touches, multitouch: multitouch)
        if !ev.isEmpty { qmp?.post("input-send-event", ["events": ev]) }
    }

    static func inputEvents(_ touches: [TouchPoint], multitouch: Bool) -> [[String: Any]] {
        func scale(_ v: Double) -> Int { Int((v * 32767).rounded()) }
        guard multitouch else {
            guard let t = touches.first(where: { $0.slot == 0 }) else { return [] }
            var ev: [[String: Any]] = [("x", t.x), ("y", t.y)].map { ["type": "abs", "data": ["axis": $0.0, "value": scale($0.1)]] }
            if t.phase != .moved { ev.append(["type": "btn", "data": ["down": t.phase == .began, "button": "left"]]) }
            return ev
        }
        var ev: [[String: Any]] = []
        for t in touches {
            func mtt(_ type: String, _ id: Int, _ axis: String, _ v: Int) {
                ev.append(["type": "mtt", "data": ["type": type, "slot": t.slot, "tracking-id": id, "axis": axis, "value": v]])
            }
            switch t.phase {
            case .began:
                mtt("begin", t.slot, "x", 0)
                ev.append(["type": "btn", "data": ["down": true, "button": "touch"]])
            case .moved: mtt("update", t.slot, "x", 0)
            case .ended:
                mtt("end", -1, "x", 0)
                if !touches.contains(where: { $0.phase != .ended }) {
                    ev.append(["type": "btn", "data": ["down": false, "button": "touch"]])
                }
                continue
            }
            mtt("data", t.slot, "x", scale(t.x)); mtt("data", t.slot, "y", scale(t.y))
        }
        return ev
    }
}
