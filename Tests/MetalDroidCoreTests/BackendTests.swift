import Foundation
import Testing
@testable import MetalDroidCore

@Suite(.serialized) @MainActor struct BackendTests {
    static let fake = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/fake-qemu.py")

    @Test func drivesQEMUProtocols() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let events = dir.appendingPathComponent("events")
        setenv("FAKE_QEMU_EVENTS", events.path, 1); defer { unsetenv("FAKE_QEMU_EVENTS") }
        let b = QEMUHvfBackend(tools: ToolLocator(overrides: [Tool.qemu.rawValue: Self.fake.path]))
        var p = VMProfile(); p.peripherals.adbPort = 45871
        try await b.start(PreparedBoot(mode: .directKernel, kernel: URL(fileURLWithPath: "/k"), cmdline: "x", directory: dir), profile: p)
        guard case .framebuffer(let fb) = b.display else { Issue.record("no framebuffer"); return }
        for _ in 0..<100 where fb.frameCount < 3 { try await Task.sleep(for: .milliseconds(30)) }
        #expect(fb.frameCount >= 3 && fb.size == (360, 640))
        #expect(await b.adbAddress() == "127.0.0.1:45871")
        // Row 600 of the test pattern is mostly blue: BGRA.
        let s = try #require(fb.snapshot())
        #expect(s.data[600 * 360 * 4] > 200)
        try await b.pause(); try await b.resume()
        b.send(touches: [.init(slot: 0, x: 0.5, y: 0.5, phase: .began)])
        #expect(b.send(key: .home) && !b.send(key: .recents))
        await b.forceStop()
        let sent = try String(contentsOf: events, encoding: .utf8)
        #expect(sent.contains("\"stop\"") && sent.contains("\"cont\"") && sent.contains("mtt") && sent.contains("ac_home"))
        var logs: [String] = []
        for await e in b.events {
            if case .log(_, let l) = e { logs.append(l) }
            if case .ended(let r) = e { #expect(r == nil); break }
        }
        #expect(logs.contains("fake serial line") && logs.contains("fake stderr line"))
    }
    @Test func reportsEarlyExit() async throws {
        let b = QEMUHvfBackend(tools: ToolLocator(overrides: [Tool.qemu.rawValue: "/usr/bin/false"]))
        await #expect(throws: (any Error).self) {
            try await b.start(PreparedBoot(mode: .directKernel, kernel: URL(fileURLWithPath: "/k"), directory: URL(fileURLWithPath: "/tmp")), profile: VMProfile())
        }
    }
}
