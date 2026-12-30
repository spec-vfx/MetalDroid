import CryptoKit
import Foundation

/// Something MetalDroid can fetch and set up by itself.
public struct SystemRecipe: Identifiable, Sendable {
    public struct Download: Sendable {
        /// Without a checksum, whoever unpacks the file has to prove where it came from.
        public let url: URL, name: String, bytes: Int64, sha256: String
        /// Disk space once unpacked.
        var unpacked: Int64 = 0
    }
    /// Also the preset it uses.
    public let id: String
    public let name: String, summary: String
    /// Kernel, vendor and a plain Android system, made for virtual devices.
    public let base: Download
    /// Replaces the base's system partition.
    public let system: Download?
    /// What the VM's own disks take after the first start.
    let running: Int64

    private static let cuttlefish = Download(
        url: URL(string: "https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/latest/raw/aosp_cf_arm64_only_phone-img-17174557.zip")!,
        name: "Android 17", bytes: 1_314_229_765, sha256: "2e28335423abb020bba47a8c2f3836e59151e7dd0e56a727b58c4680f0e1c538", unpacked: 2_200_000_000)
    public static let all = [
        SystemRecipe(id: "coloros17", name: "ColorOS 17", summary: "OPPO's Android, from the AxisGSI community port", base: cuttlefish,
                     system: Download(url: URL(string: "https://sourceforge.net/projects/axisgsiupdates/files/coloros/ColorOS-17-PLG110-1789230151842-18092026-AxisGSI.zip/download")!,
                                      name: "ColorOS 17", bytes: 3_435_589_433, sha256: "13919439e823d0df07cd644c15bf875d537fe2d2d139d62dbba19f29d1345552", unpacked: 6_900_000_000), running: 12_000_000_000),
        SystemRecipe(id: "aosp17", name: "Android 17", summary: "Pure Android, straight from Google", base: cuttlefish, system: nil, running: 4_000_000_000),
    ]
    public static func named(_ id: String) -> SystemRecipe? { all.first { $0.id == id } }
}

public struct InstallProgress: Equatable, Sendable {
    public var text: String
    /// nil while there's nothing honest to measure.
    public var fraction: Double?
    public init(_ text: String, _ fraction: Double? = nil) { self.text = text; self.fraction = fraction }
}

public struct SystemInstaller: Sendable {
    let imagesDir: URL, downloadsDir: URL
    let session: URLSession
    public init(store: ProfileStore, session: URLSession = .shared) {
        imagesDir = store.imagesDir; downloadsDir = store.root.appendingPathComponent("Downloads"); self.session = session
    }

    static func files(_ p: VMProfile, _ wanted: (String) -> Bool) -> [String: String]? {
        let f = p.images.partitions.filter { wanted($0.key) }
        return !f.isEmpty && f.values.allSatisfy { FileManager.default.fileExists(atPath: $0) } ? f : nil
    }
    /// Images another VM already has. Copying them is instant and takes no space.
    static func localBase(_ profiles: [VMProfile]) -> [String: String]? {
        profiles.lazy.filter { p in SystemRecipe.named(p.presetID) != nil && ["super", "boot", "vendor_boot", "init_boot"].allSatisfy { p.images.partitions[$0] != nil } }
            .compactMap { files($0) { !BootPlanner.isLogical($0) } }.first
    }
    static func localSystem(_ r: SystemRecipe, _ profiles: [VMProfile]) -> [String: String]? {
        profiles.lazy.filter { $0.presetID == r.id }.compactMap { files($0) { $0 == "system" } }.first
    }

    /// What installing would download, given the VMs already here.
    public static func bytesToDownload(_ r: SystemRecipe, having profiles: [VMProfile]) -> Int64 {
        (localBase(profiles) == nil ? r.base.bytes : 0) + (localSystem(r, profiles) == nil ? r.system?.bytes ?? 0 : 0)
    }

    /// Returns the profile with everything attached and ready to start.
    public func install(_ r: SystemRecipe, into p: VMProfile, having profiles: [VMProfile],
                        progress: @escaping @Sendable (InstallProgress) -> Void) async throws -> VMProfile {
        var p = p
        p.images = ImageConfig()
        let base = Self.localBase(profiles), system = Self.localSystem(r, profiles)
        let total = Self.bytesToDownload(r, having: profiles)
        // Each zip is deleted once unpacked, before the VM's own disks exist.
        let need = (base == nil ? r.base.unpacked : 0) + (system == nil ? r.system?.unpacked ?? 0 : 0) + max(r.running, total)
        if let free = try imagesDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free < need {
            throw MDError("Not enough disk space. \(r.name) needs \(formatBytes(need)) to set up, and \(formatBytes(free)) is free.")
        }
        var made: [URL] = []
        do {
            var before: Int64 = 0
            func add(_ d: SystemRecipe.Download, _ local: [String: String]?, only: Set<String>? = nil) async throws {
                if let local {
                    progress(.init("Copying"))
                    let dir = imagesDir.appendingPathComponent(UUID().uuidString)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); made.append(dir)
                    for (name, path) in local {
                        let to = dir.appendingPathComponent("\(name).img")
                        try VMDisks.clone(URL(fileURLWithPath: path), to: to); p.images.partitions[name] = to.path
                    }
                    return
                }
                let done = before
                let zip = try await download(d) { n in progress(.init("Downloading", Double(done + n) / Double(max(1, total)))) }
                before += d.bytes
                progress(.init("Unpacking"))
                var items = try await ROMImporter.analyze([zip]).items
                if let only { for i in items.indices { items[i].selected = only.contains(items[i].partition) } }
                p = try await ROMImporter.run(items, into: p, imagesDir: imagesDir) { _ in }
                if let f = p.images.partitions[only?.first ?? "super"] { made.append(URL(fileURLWithPath: f).deletingLastPathComponent()) }
                try? FileManager.default.removeItem(at: zip)
            }
            try await add(r.base, base)
            if let s = r.system {
                try await add(s, system, only: ["system"])
                guard let f = p.images.partitions["system"] else { throw MDError("The \(s.name) download has no system image.") }
                progress(.init("Getting it ready"))
                try await ColorOSPort.adapt(URL(fileURLWithPath: f))
            }
            return p
        } catch {
            made.forEach { try? FileManager.default.removeItem(at: $0) }
            throw error
        }
    }

    /// Continues where an interrupted download stopped, and keeps the file only if it's exactly the expected one.
    func download(_ d: SystemRecipe.Download, _ progress: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
        let part = downloadsDir.appendingPathComponent(d.sha256.isEmpty ? d.url.lastPathComponent : d.sha256.prefix(16) + ".zip")
        func size() -> Int64 { (try? fm.attributesOfItem(atPath: part.path)[.size] as? Int64) ?? 0 }
        if size() > d.bytes { try fm.removeItem(at: part) }
        var failures = 0
        while size() < d.bytes {
            let had = size()
            do { try await Transfer(part, from: had, progress).run(d.url, session) }
            catch {
                if Task.isCancelled { throw CancellationError() }
                // Mirrors drop long downloads. Give up only when several tries in a row get nowhere.
                failures = size() > had ? 0 : failures + 1
                if failures >= 4 { throw MDError("The download stopped: \(error.localizedDescription) Try again to continue from here.") }
                try await Task.sleep(for: .seconds(2 * max(1, failures)))
            }
        }
        progress(d.bytes)
        guard try size() == d.bytes && (d.sha256.isEmpty || Self.sha256(part) == d.sha256) else {
            try? fm.removeItem(at: part)
            throw MDError("The \(d.name) download arrived damaged and was deleted. Try again.")
        }
        return part
    }

    static func sha256(_ u: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: u)
        defer { try? h.close() }
        var s = SHA256()
        while try autoreleasepool(invoking: {
            guard let d = try h.read(upToCount: 8 << 20), !d.isEmpty else { return false }
            s.update(data: d); return true
        }) { try Task.checkCancellation() }
        return s.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Streams one response into a file.
private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let url: URL, progress: @Sendable (Int64) -> Void
    private var offset: Int64, file: FileHandle?, failure: Error?
    private var reported = Date.distantPast
    private var done: CheckedContinuation<Void, Error>?

    init(_ url: URL, from offset: Int64, _ progress: @escaping @Sendable (Int64) -> Void) { self.url = url; self.offset = offset; self.progress = progress }

    func run(_ source: URL, _ session: URLSession) async throws {
        var r = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        r.setValue("MetalDroid", forHTTPHeaderField: "User-Agent")
        if offset > 0 { r.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let own = URLSession(configuration: session.configuration, delegate: self, delegateQueue: nil), task = own.dataTask(with: r)
        defer { own.finishTasksAndInvalidate(); try? file?.close() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { done = $0; task.resume() }
        } onCancel: { task.cancel() }
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive r: URLResponse) async -> URLSession.ResponseDisposition {
        let code = (r as? HTTPURLResponse)?.statusCode ?? 0
        do {
            guard code == 200 || code == 206 else { throw MDError("The server answered \(code).") }
            guard r.mimeType != "text/html" else { throw MDError("The server sent a web page instead of the file.") }
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            let f = try FileHandle(forWritingTo: url)
            // 200 means the server ignored the range and is sending everything again.
            if code == 200 { offset = 0 }
            try f.truncate(atOffset: UInt64(offset)); try f.seekToEnd()
            file = f
            return .allow
        } catch { failure = error; return .cancel }
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive d: Data) {
        do { try file?.write(contentsOf: d) } catch { failure = error; dataTask.cancel(); return }
        offset += Int64(d.count)
        if reported.timeIntervalSinceNow < -0.1 { reported = Date(); progress(offset) }
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError e: Error?) {
        if let e = failure ?? e { done?.resume(throwing: e) } else { done?.resume() }
        done = nil
    }
}
