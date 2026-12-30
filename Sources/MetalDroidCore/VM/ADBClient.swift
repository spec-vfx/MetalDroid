import Foundation

public struct ADBClient: Sendable {
    public let executable: URL
    public let serial: String
    public init(executable: URL, serial: String) { self.executable = executable; self.serial = serial }

    public func connect() async -> Bool {
        let r = try? await ProcessRunner.run(executable, ["connect", serial], timeout: 5)
        guard r?.text.contains("connected to") == true else { return false }
        // adb keeps a dead entry from an earlier run and calls it "already connected". Drop it so the next try is fresh.
        let state = try? await ProcessRunner.run(executable, ["-s", serial, "get-state"], timeout: 5)
        if state?.text.trimmingCharacters(in: .whitespacesAndNewlines) == "device" { return true }
        await disconnect()
        return false
    }
    public func disconnect() async { _ = try? await ProcessRunner.run(executable, ["disconnect", serial], timeout: 5) }

    @discardableResult
    public func shell(_ command: String, timeout: TimeInterval? = 30) async throws -> ProcessResult {
        try await ProcessRunner.run(executable, ["-s", serial, "shell", command], timeout: timeout)
    }

    /// The only signal MetalDroid accepts as "Android is running".
    public func bootCompleted() async -> Bool {
        let r = try? await shell("getprop sys.boot_completed", timeout: 5)
        return r?.status == 0 && r?.text.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    /// Fixes that need a running system. Returns a line for the log for each one that was applied.
    public func adaptGuest(quiet: Bool = true) async -> [String] {
        var done: [String] = []
        // This service copies every log line to an emulated console, whether or not anyone reads it.
        if quiet { _ = try? await shell("[ $(id -u) = 0 ] && S= || S='su 0'; $S setprop ctl.stop seriallogging") }
        // Cuttlefish's own HEVC decoder can't draw to the screen. Without its entry in the codec list, apps get
        // Android's software decoder. The change is a mount, so it lasts until the VM stops.
        let hevc = """
            L=/vendor/etc/media_codecs.xml; grep -q c2.cuttlefish.hevc.decoder $L || exit 9
            [ $(id -u) = 0 ] && S= || S="su 0"
            $S sh -c "sed '/<MediaCodec name=.c2.cuttlefish.hevc.decoder/,/<.MediaCodec>/d' $L > /dev/metaldroid_codecs.xml
            chmod 644 /dev/metaldroid_codecs.xml; chcon u:object_r:vendor_configs_file:s0 /dev/metaldroid_codecs.xml
            nsenter -t 1 -m -- mount --bind /dev/metaldroid_codecs.xml $L && setprop ctl.restart media" || exit 1
            sleep 3; ! grep -q c2.cuttlefish.hevc.decoder $L
            """
        if (try? await shell(hevc))?.status == 0 { done.append("Switched HEVC video to Android's own decoder, because the virtual device's can't draw to the screen.") }
        // ColorOS expects phone parts a VM lacks. Without an NFC chip its NFC app crashes in a loop, and without OPPO's
        // charger service it reports a voltage error until unplugged once. Its live wallpaper gives up after a video error.
        let coloros = """
            [ -n "$(getprop ro.build.version.oplusrom)" ] || exit 9
            pm disable-user --user 0 com.android.nfc; am force-stop com.android.wallpaper.livepicker
            # These two write several errors for every frame, about hardware a VM doesn't have.
            [ $(id -u) = 0 ] && S= || S="su 0"; $S setprop log.tag.GED S; $S setprop log.tag.DispDeJitter S
            dumpsys battery unplug; sleep 3; dumpsys battery reset
            """
        if (try? await shell(coloros))?.status == 0 { done.append("ColorOS: turned off NFC, which a VM doesn't have, and cleared the false charger warning.") }
        return done
    }

    public func key(_ k: GuestKey) async throws {
        let code = switch k {
        case .home: 3
        case .back: 4
        case .recents: 187
        case .power: 26
        case .volumeUp: 24
        case .volumeDown: 25
        }
        try await check(shell("input keyevent \(code)"))
    }

    /// How Android is drawing right now, in quarter turns counterclockwise. An app may ignore or force a rotation.
    public func rotation() async -> Int? {
        guard let t = try? await shell("dumpsys window displays | grep -m1 -oE 'mCurrentRotation=ROTATION_[0-9]+'", timeout: 5).text,
              let n = Int(t.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "_").last ?? "") else { return nil }
        return n / 90 % 4
    }
    /// Turns the device on its side, or back upright. Phone apps often insist on portrait, so Android is told to follow the device.
    public func rotate() async throws {
        let sideways = await rotation() != 0
        try await check(shell("settings put system accelerometer_rotation 0 && settings put system user_rotation \(sideways ? 0 : 1) && cmd window fixed-to-user-rotation \(sideways ? "default" : "enabled")"))
    }

    public func screenshot() async throws -> Data {
        let r = try await ProcessRunner.run(executable, ["-s", serial, "exec-out", "screencap", "-p"])
        guard r.output.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { throw MDError("Android didn't return a screenshot. \(r.errorText)") }
        return r.output
    }

    public func type(_ text: String) async throws {
        // `input text` handles ASCII only, and reads %s as a space.
        guard text.allSatisfy(\.isASCII) else { throw MDError("Only plain ASCII text can be pasted through adb") }
        for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if i > 0 { try await check(shell("input keyevent 66")) }
            if !line.isEmpty { try await check(shell("input text \(Self.quoteForInput(String(line)))")) }
        }
    }

    static func quoteForInput(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: " ", with: "%s").replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func check(_ r: ProcessResult) throws {
        guard r.status == 0 else { throw MDError("adb: \(r.errorText.isEmpty ? r.text : r.errorText)") }
    }

    /// Streams logcat until the returned process is terminated.
    public func logcat(_ line: @escaping @Sendable (String) -> Void) throws -> Process {
        let p = Process(), out = Pipe()
        p.executableURL = executable
        p.arguments = ["-s", serial, "logcat", "-v", "threadtime", "-T", "500"]
        p.standardInput = FileHandle.nullDevice; p.standardOutput = out; p.standardError = out
        let split = LineSplitter(line)
        out.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { split.flush(); h.readabilityHandler = nil } else { split.feed(d) }
        }
        try p.run()
        return p
    }
}
