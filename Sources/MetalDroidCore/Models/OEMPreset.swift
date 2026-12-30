import Foundation

/// A template shipped as JSON. `profile` holds only the keys that differ from VMProfile defaults.
public struct OEMPreset: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let summary: String
    public let notes: [String]
    public let expectedPartitions: [String]
    public let template: VMProfile

    public func makeProfile() -> VMProfile {
        var p = template
        p.id = UUID()
        p.presetID = id
        p.name = name
        p.macAddress = VMProfile.randomMAC()
        p.createdAt = VMProfile().createdAt
        p.compute.cpuCores = min(p.compute.cpuCores, HostLimits.maxCores)
        p.compute.memoryMB = min(p.compute.memoryMB, HostLimits.recommendedMemoryMB)
        return p
    }

    public static let all: [OEMPreset] = {
        guard let dir = CoreResources.presets,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return [] }
        return files.filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { try? load(Data(contentsOf: $0)) }
    }()

    public static func named(_ id: String) -> OEMPreset? { all.first { $0.id == id } }

    public static func load(_ data: Data) throws -> OEMPreset {
        struct Header: Decodable {
            let id, name, summary: String
            let notes, expectedPartitions: [String]
        }
        let h = try JSONDecoder().decode(Header.self, from: data)
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let body = try JSONSerialization.data(withJSONObject: root["profile"] ?? [:])
        return OEMPreset(id: h.id, name: h.name, summary: h.summary, notes: h.notes,
                         expectedPartitions: h.expectedPartitions, template: try ProfileCoding.decode(body))
    }
}

public enum HostLimits {
    public static let maxCores = max(2, ProcessInfo.processInfo.activeProcessorCount)
    public static let memoryMB = Int(ProcessInfo.processInfo.physicalMemory / 1_048_576)
    /// Leave macOS at least half the machine by default.
    public static let recommendedMemoryMB = max(2048, memoryMB / 2)
    public static let maxMemoryMB = max(2048, min(16384, memoryMB))
}

enum CoreResources {
    /// SwiftPM's Bundle.module does not look in Contents/Resources of a hand-assembled .app.
    static let presets: URL? = {
        let packaged = Bundle.main.resourceURL?
            .appendingPathComponent("MetalDroid_MetalDroidCore.bundle")
        if let packaged, let b = Bundle(url: packaged),
           let u = b.resourceURL?.appendingPathComponent("Presets"),
           FileManager.default.fileExists(atPath: u.path) { return u }
        return Bundle.module.resourceURL?.appendingPathComponent("Presets")
    }()
}
