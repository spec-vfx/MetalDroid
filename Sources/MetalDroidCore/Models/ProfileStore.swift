import Foundation

/// JSON with defaults: keys missing from a hand-edited or older file take the model's default value.
public enum ProfileCoding {
    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    public static func encode(_ p: VMProfile) throws -> Data { try encoder().encode(p) }
    public static func decode(_ data: Data) throws -> VMProfile { try decode(data, defaults: VMProfile()) }

    static func decode<T: Codable>(_ data: Data, defaults: T) throws -> T {
        let base = try JSONSerialization.jsonObject(with: encoder().encode(defaults))
        let over = try JSONSerialization.jsonObject(with: data)
        let merged = try JSONSerialization.data(withJSONObject: merge(base, over))
        return try decoder().decode(T.self, from: merged)
    }

    private static func merge(_ base: Any, _ over: Any) -> Any {
        guard let b = base as? [String: Any], let o = over as? [String: Any] else { return over }
        return b.merging(o) { merge($0, $1) }
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var appearance = "system"
    /// Tool name -> path, for binaries outside PATH and Homebrew.
    public var toolPaths: [String: String] = [:]
    public var consoleLineLimit = 5000
    public init() {}
}

public struct ProfileStore: Sendable {
    public let root: URL
    public var profilesDir: URL { root.appendingPathComponent("Profiles") }
    public var imagesDir: URL { root.appendingPathComponent("Images") }
    public var vmsDir: URL { root.appendingPathComponent("VMs") }
    private var settingsURL: URL { root.appendingPathComponent("settings.json") }

    /// METALDROID_HOME points a run at a separate library, for testing.
    public static var defaultRoot: URL {
        if let p = ProcessInfo.processInfo.environment["METALDROID_HOME"], !p.isEmpty { return URL(fileURLWithPath: p) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MetalDroid")
    }

    public init(root: URL = ProfileStore.defaultRoot) throws {
        self.root = root
        for d in [profilesDir, imagesDir, vmsDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
    }

    private func url(_ id: UUID) -> URL { profilesDir.appendingPathComponent("\(id.uuidString).json") }
    public func vmDirectory(_ id: UUID) -> URL { vmsDir.appendingPathComponent(id.uuidString) }

    public func save(_ p: VMProfile) throws { try ProfileCoding.encode(p).write(to: url(p.id), options: .atomic) }

    /// Unreadable files are reported, never deleted or skipped silently.
    public func loadAll() -> (profiles: [VMProfile], errors: [String]) {
        var out: [VMProfile] = [], errors: [String] = []
        let files = (try? FileManager.default.contentsOfDirectory(at: profilesDir, includingPropertiesForKeys: nil)) ?? []
        for f in files where f.pathExtension == "json" {
            do { out.append(try ProfileCoding.decode(Data(contentsOf: f))) }
            catch { errors.append("\(f.lastPathComponent): \(error.localizedDescription)") }
        }
        return (out.sorted { ($0.createdAt, $0.name) < ($1.createdAt, $1.name) }, errors)
    }

    /// Moves the profile and its disks to the Trash.
    public func trash(_ id: UUID) throws {
        let dir = vmDirectory(id)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.trashItem(at: dir, resultingItemURL: nil)
        }
        try FileManager.default.trashItem(at: url(id), resultingItemURL: nil)
    }

    public func loadSettings() -> AppSettings {
        guard let d = try? Data(contentsOf: settingsURL) else { return AppSettings() }
        return (try? ProfileCoding.decode(d, defaults: AppSettings())) ?? AppSettings()
    }

    public func save(_ s: AppSettings) throws {
        try ProfileCoding.encoder().encode(s).write(to: settingsURL, options: .atomic)
    }
}
