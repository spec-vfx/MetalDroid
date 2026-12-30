import Foundation

/// The two Google packages MetalDroid needs: the emulator's graphics library and adb. Google's terms don't allow
/// passing them on, so each person gets them from Google, into MetalDroid's own folder.
public struct AndroidTools: Sendable {
    struct Package: Sendable {
        let folder: String, probe: String, download: SystemRecipe.Download
        /// What to unpack, and what to leave out.
        let include: [String], exclude: [String]
    }
    public static let termsURL = URL(string: "https://developer.android.com/studio/terms")!
    /// The emulator version MetalDroid's engine was tested with.
    static let packages = [
        Package(folder: "emulator", probe: "lib64/libgfxstream_backend.dylib",
                download: .init(url: URL(string: "https://dl.google.com/android/repository/emulator-darwin_aarch64-16428233.zip")!,
                                name: "Android Emulator", bytes: 416_112_708, sha256: "", unpacked: 700_000_000),
                include: ["emulator/lib64/*", "emulator/NOTICE*", "emulator/source.properties"], exclude: ["emulator/lib64/qt/*"]),
        Package(folder: "platform-tools", probe: "adb",
                download: .init(url: URL(string: "https://dl.google.com/android/repository/platform-tools_r37.0.3-darwin.zip")!,
                                name: "Android tools", bytes: 16_597_626, sha256: "", unpacked: 40_000_000),
                include: ["platform-tools/adb", "platform-tools/NOTICE*", "platform-tools/source.properties"], exclude: []),
    ]
    /// Laid out like an Android SDK.
    public static func folder(_ root: URL = ProfileStore.defaultRoot) -> URL { root.appendingPathComponent("Android") }

    let root: URL, installer: SystemInstaller, packages: [Package], requirement: String
    public init(store: ProfileStore) {
        self.init(store: store, packages: Self.packages, requirement: #"anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV""#)
    }
    init(store: ProfileStore, packages: [Package], requirement: String) {
        root = Self.folder(store.root); installer = SystemInstaller(store: store); self.packages = packages; self.requirement = requirement
    }

    private func wanted(_ t: ToolLocator) -> [Package] {
        packages.filter { $0.folder == "emulator" ? t.engine == nil : t.locate(.adb) == nil }
    }
    public func bytesNeeded(_ t: ToolLocator) -> Int64 { wanted(t).reduce(0) { $0 + $1.download.bytes } }

    public func install(_ t: ToolLocator, progress: @escaping @Sendable (InstallProgress) -> Void) async throws {
        let list = wanted(t), total = Double(max(1, bytesNeeded(t)))
        var before: Int64 = 0
        for p in list {
            let start = before
            let zip = try await installer.download(p.download) { progress(.init("Downloading", Double(start + $0) / total)) }
            before += p.download.bytes
            progress(.init("Unpacking"))
            do { try await unpack(p, zip) } catch {
                if !(error is CancellationError) { try? FileManager.default.removeItem(at: zip) }
                throw error
            }
            try? FileManager.default.removeItem(at: zip)
        }
    }

    /// Puts the package in place only once everything in it that can run proves to be Google's.
    private func unpack(_ p: Package, _ zip: URL) async throws {
        let fm = FileManager.default, tmp = root.appendingPathComponent(".new-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let r = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/unzip"), ["-q", zip.path] + p.include + (p.exclude.isEmpty ? [] : ["-x"] + p.exclude) + ["-d", tmp.path], timeout: nil)
        // 11 means a pattern matched nothing, which the check for `probe` below covers.
        guard r.status == 0 || r.status == 11 else { throw MDError("The \(p.download.name) download couldn't be unpacked. \(r.errorText)") }
        let made = tmp.appendingPathComponent(p.folder)
        guard fm.fileExists(atPath: made.appendingPathComponent(p.probe).path) else { throw MDError("The \(p.download.name) download doesn't have the expected files.") }
        let code = try Self.executables(made)
        let check = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/codesign"), ["--verify", "--strict", "-R=" + requirement] + code.map(\.path), timeout: 120)
        guard !code.isEmpty, check.status == 0 else { throw MDError("The \(p.download.name) download isn't signed by Google, so it was deleted.") }
        let to = root.appendingPathComponent(p.folder)
        if fm.fileExists(atPath: to.path) { try fm.removeItem(at: to) }
        try fm.moveItem(at: made, to: to)
    }

    /// Every Mach-O file, whatever it's called.
    static func executables(_ dir: URL) throws -> [URL] {
        var out: [URL] = []
        for case let u as URL in FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) ?? .init() {
            guard try u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let h = try FileHandle(forReadingFrom: u); defer { try? h.close() }
            let m = try h.read(upToCount: 4) ?? Data()
            if m == Data([0xCF, 0xFA, 0xED, 0xFE]) || m == Data([0xCA, 0xFE, 0xBA, 0xBE]) { out.append(u) }
        }
        return out
    }
}
