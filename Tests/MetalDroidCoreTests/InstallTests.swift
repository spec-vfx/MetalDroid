import Foundation
import Testing
@testable import MetalDroidCore

private func fixture(_ n: String) -> URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(n)") }

@Suite struct ColorOSPortTests {
    private func image() throws -> URL {
        let u = try tempDir().appendingPathComponent("system.img")
        try Unpack.gzip(Data(contentsOf: fixture("coloros-mini.ext4.gz"))).write(to: u)
        return u
    }
    @Test func readsFiles() throws {
        let fs = try Ext4Image(image())
        let rc = try #require(try fs.find("/system/etc/init/vndk.rc"))
        #expect(String(decoding: try fs.read(rc), as: UTF8.self).contains("restart surfaceflinger"))
        #expect(try fs.find("/system/etc/none") == nil && fs.find("/system/etc/init/vndk.rc/x") == nil)
    }
    @Test func adaptsOnceAndKeepsSizes() async throws {
        let u = try image(), before = try Data(contentsOf: u)
        #expect(try await ColorOSPort.adapt(u).count == 3)
        let after = try Data(contentsOf: u), fs = try Ext4Image(u)
        let rc = String(decoding: try fs.read(#require(try fs.find("/system/etc/init/vndk.rc"))), as: UTF8.self)
        #expect(rc.contains("    stop seriallogging    \n\non boot\n    start other\n") && !rc.contains("surfaceflinger"))
        #expect(before.count == after.count && zip(before, after).filter { $0 != $1 }.count < 40)
        #expect(try await ColorOSPort.adapt(u).isEmpty)
        #expect(try Data(contentsOf: u) == after)
    }
    @Test func refusesOtherSizesAndOtherFiles() async throws {
        let fs = try Ext4Image(image(), writable: true), rc = try #require(try fs.find("/system/etc/init/vndk.rc"))
        #expect(throws: MDError.self) { try fs.overwrite(rc, Data("short".utf8)) }
        let junk = try tempDir().appendingPathComponent("x.img"); try bytes(8192).write(to: junk)
        await #expect(throws: MDError.self) { try await ColorOSPort.adapt(junk) }
    }
}

@Suite struct SystemInstallerTests {
    private func serve(_ f: URL) throws -> (Process, String) {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3"); p.arguments = ["-I", fixture("flaky-server.py").path, f.path]; p.standardOutput = out
        try p.run()
        let port = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return (p, "http://127.0.0.1:\(port)")
    }
    @Test(.timeLimit(.minutes(1)), arguments: ["/file", "/norange"]) func downloadSurvivesDrops(_ path: String) async throws {
        let dir = try tempDir(), f = dir.appendingPathComponent("f"); try bytes(600_000).write(to: f)
        let (p, base) = try serve(f); defer { p.terminate() }
        let i = SystemInstaller(store: try ProfileStore(root: dir))
        let d = SystemRecipe.Download(url: URL(string: base + path)!, name: "Test", bytes: 600_000, sha256: try SystemInstaller.sha256(f))
        let got = try await i.download(d) { _ in }
        #expect(try Data(contentsOf: got) == bytes(600_000))
    }
    @Test(.timeLimit(.minutes(1))) func damagedDownloadIsDeleted() async throws {
        let dir = try tempDir(), f = dir.appendingPathComponent("f"); try bytes(90_000).write(to: f)
        let (p, base) = try serve(f); defer { p.terminate() }
        let i = SystemInstaller(store: try ProfileStore(root: dir))
        let d = SystemRecipe.Download(url: URL(string: base + "/file")!, name: "Test", bytes: 90_000, sha256: String(repeating: "0", count: 64))
        await #expect(throws: MDError.self) { try await i.download(d) { _ in } }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("Downloads").path).isEmpty)
    }
    @Test func reusesImagesFromOtherVMs() async throws {
        let store = try ProfileStore(root: tempDir()), src = try tempDir()
        var have = VMProfile(); have.presetID = "coloros17"
        for n in ["super", "boot", "vendor_boot", "init_boot", "system"] {
            let u = src.appendingPathComponent("\(n).img"); try Data(n.utf8).write(to: u); have.images.partitions[n] = u.path
        }
        let aosp = try #require(SystemRecipe.named("aosp17")), color = try #require(SystemRecipe.named("coloros17"))
        #expect(SystemInstaller.bytesToDownload(aosp, having: []) == aosp.base.bytes)
        #expect(SystemInstaller.bytesToDownload(aosp, having: [have]) == 0 && SystemInstaller.bytesToDownload(color, having: [have]) == 0)
        have.presetID = "aosp17"
        #expect(SystemInstaller.bytesToDownload(color, having: [have]) == color.system?.bytes)
        let p = try await SystemInstaller(store: store).install(aosp, into: VMProfile(), having: [have]) { _ in }
        #expect(Set(p.images.partitions.keys) == ["super", "boot", "vendor_boot", "init_boot"])
        #expect(p.images.partitions.values.allSatisfy { $0.hasPrefix(store.imagesDir.path) })
        for r in SystemRecipe.all { #expect(OEMPreset.named(r.id) != nil) }
    }
}
