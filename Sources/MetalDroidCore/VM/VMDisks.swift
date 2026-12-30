import Foundation

public struct Snapshot: Codable, Identifiable, Sendable, Hashable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
}

/// A VM's writable storage. Everything here is an APFS clone or a sparse file, so source images
/// stay untouched and snapshots cost only what changes.
public struct VMDisks: Sendable {
    public let root: URL
    public var disks: URL { root.appendingPathComponent("disks") }
    var snapshotsDir: URL { root.appendingPathComponent("snapshots") }
    public var system: URL { disks.appendingPathComponent("system.img") }
    public var systemQcow2: URL { disks.appendingPathComponent("system.qcow2") }
    public var userdata: URL { disks.appendingPathComponent("userdata.img") }
    var stamp: URL { disks.appendingPathComponent("sources.txt") }

    public init(root: URL) throws {
        self.root = root
        for d in [disks, snapshotsDir] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    }

    public static func clone(_ from: URL, to: URL) throws {
        if clonefile(from.path, to.path, 0) == 0 { return }
        let code = errno
        // EXDEV: other volume. ENOTSUP: not APFS. Both need a real copy.
        guard code == EXDEV || code == ENOTSUP else {
            throw MDError("Can't copy \(from.lastPathComponent): \(String(cString: strerror(code)))")
        }
        try SparseFileWriter.copy(FileReader(from), to: to)
    }

    /// Guests always see a disk this large, but the file only grows as data is written.
    public func ensureUserdata(gigabytes: Int, partitioned: Bool, metadata: Bool = true) throws {
        guard !FileManager.default.fileExists(atPath: userdata.path) else { return }
        let size = Int64(max(4, gigabytes)) << 30
        if partitioned {
            // metadata holds userdata's encryption keys, so the two are created and wiped together.
            try GPTDisk.write((metadata ? [.init(name: "metadata", blank: 64 << 20)] : []) + [.init(name: "userdata", blank: size)], to: userdata)
        } else {
            _ = try SparseFileWriter(userdata, size: size)
        }
    }

    /// The next boot recreates what this removes.
    public func wipeUserdata(includingSystem: Bool) throws {
        for u in [userdata] + (includingSystem ? [system, systemQcow2, stamp] : [])
        where FileManager.default.fileExists(atPath: u.path) {
            try FileManager.default.removeItem(at: u)
        }
    }

    /// Actual blocks used on disk, not the advertised size.
    public var bytesUsed: Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey]
        let e = FileManager.default.enumerator(at: disks, includingPropertiesForKeys: Array(keys))
        return (e?.allObjects as? [URL] ?? []).reduce(0) {
            $0 + Int64((try? $1.resourceValues(forKeys: keys))?.totalFileAllocatedSize ?? 0)
        }
    }

    public func snapshots() -> [Snapshot] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: snapshotsDir, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap {
            try? ProfileCoding.decoder().decode(Snapshot.self, from: Data(contentsOf: $0.appendingPathComponent("snapshot.json")))
        }.sorted { $0.createdAt > $1.createdAt }
    }

    private func dir(_ s: Snapshot) -> URL { snapshotsDir.appendingPathComponent(s.id.uuidString) }

    @discardableResult
    public func takeSnapshot(named name: String) throws -> Snapshot {
        let files = try FileManager.default.contentsOfDirectory(at: disks, includingPropertiesForKeys: nil)
        guard !files.isEmpty else { throw MDError("Boot this VM once before taking a snapshot. It has no disks yet.") }
        let s = Snapshot(id: UUID(), name: name, createdAt: Date())
        // Built under a temporary name so a failure never leaves a half snapshot.
        let tmp = snapshotsDir.appendingPathComponent(".\(s.id.uuidString)")
        do {
            try FileManager.default.createDirectory(at: tmp.appendingPathComponent("disks"), withIntermediateDirectories: true)
            for f in files { try Self.clone(f, to: tmp.appendingPathComponent("disks/\(f.lastPathComponent)")) }
            try ProfileCoding.encoder().encode(s).write(to: tmp.appendingPathComponent("snapshot.json"))
            try FileManager.default.moveItem(at: tmp, to: dir(s))
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        return s
    }

    public func restore(_ s: Snapshot) throws {
        let fm = FileManager.default
        let source = dir(s).appendingPathComponent("disks"), tmp = root.appendingPathComponent("restoring")
        try? fm.removeItem(at: tmp)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        for f in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
            try Self.clone(f, to: tmp.appendingPathComponent(f.lastPathComponent))
        }
        _ = try fm.replaceItemAt(disks, withItemAt: tmp)
    }

    public func delete(_ s: Snapshot) throws { try FileManager.default.removeItem(at: dir(s)) }
}
