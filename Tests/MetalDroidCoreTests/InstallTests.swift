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
    /// The tools have no published checksum, so only files signed by the right people may land in the folder.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func androidToolsMustBeSigned(_ genuine: Bool) async throws {
        let dir = try tempDir(), src = dir.appendingPathComponent("platform-tools"), zip = dir.appendingPathComponent("t.zip"), fm = FileManager.default
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        try fm.copyItem(atPath: "/bin/echo", toPath: src.appendingPathComponent("adb").path)
        if !genuine { try fm.copyItem(at: #require(Bundle(for: Probe.self).executableURL), to: src.appendingPathComponent("extra")) }
        _ = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-c", "-k", "--keepParent", src.path, zip.path])
        let size = try #require(try fm.attributesOfItem(atPath: zip.path)[.size] as? Int64)
        let (p, base) = try serve(zip); defer { p.terminate() }
        let store = try ProfileStore(root: dir.appendingPathComponent("home"))
        let package = AndroidTools.Package(folder: "platform-tools", probe: "adb", download: .init(url: URL(string: base + "/t.zip")!, name: "Test", bytes: size, sha256: ""),
                                           include: ["platform-tools/*"], exclude: [])
        let tools = AndroidTools(store: store, packages: [package], requirement: "anchor apple"), adb = AndroidTools.folder(store.root).appendingPathComponent("platform-tools/adb")
        #expect(tools.bytesNeeded(noTools) == size)
        if genuine {
            try await tools.install(noTools) { _ in }
            #expect(fm.isExecutableFile(atPath: adb.path))
        } else {
            await #expect(throws: MDError.self) { try await tools.install(noTools) { _ in } }
            #expect(!fm.fileExists(atPath: adb.path))
        }
        #expect(try fm.contentsOfDirectory(atPath: store.root.appendingPathComponent("Downloads").path).isEmpty)
    }
    private final class Probe {}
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
