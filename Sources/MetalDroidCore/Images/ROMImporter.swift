import Foundation

public struct ImportItem: Identifiable, Sendable {
    enum Source: Sendable {
        case file(URL)
        case zip(URL, entry: String)
        /// payload.bin on disk, or stored inside a zip.
        case payload(URL, zipEntry: String?, partition: String)
    }
    public let id = UUID()
    public var report: ImageReport
    let source: Source
    public var selected = true
    public var partition: String { report.partitionName }
}

public struct ImportAnalysis: Sendable {
    public var items: [ImportItem] = []
    public var findings: [Finding] = []
}

/// Two steps: `analyze` only reads, `run` writes copies into MetalDroid's own folder.
public enum ROMImporter {
    private static let unzip = URL(fileURLWithPath: "/usr/bin/unzip")
    private static let zipinfo = URL(fileURLWithPath: "/usr/bin/zipinfo")

    /// Present only in firmware for a physical phone.
    static let phoneMarkers: Set = ["xbl", "xbl_config", "abl", "tz", "hyp", "aop", "modem", "dsp", "bluetooth", "devcfg",
                                    "preloader_raw", "lk", "md1img", "scp", "tee", "sspm", "gz", "bl31", "tzsw", "ldfw"]

    public static func analyze(_ urls: [URL]) async throws -> ImportAnalysis {
        var a = ImportAnalysis()
        for u in urls {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
            let files = isDir.boolValue
                ? try FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)
                    .filter { ["img", "raw", "qcow2", "zip", "bin"].contains($0.pathExtension.lowercased()) }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                : [u]
            if files.isEmpty { a.findings.append(.init(.warning, "\(u.lastPathComponent) has no image files in it.")) }
            for f in files {
                try Task.checkCancellation()
                do { a.items += try await analyze(file: f) }
                catch is CancellationError { throw CancellationError() }
                catch { a.findings.append(.init(.blocking, "\(f.lastPathComponent): \(error.localizedDescription)")) }
            }
        }
        for i in a.items.indices where ["userdata", "metadata"].contains(a.items[i].partition) {
            a.items[i].selected = false
            a.findings.append(.init(.info, "\(a.items[i].report.name) isn't needed. Every VM gets its own."))
        }
        a.findings += assess(a.items.map(\.report))
        return a
    }

    private static func analyze(file u: URL) async throws -> [ImportItem] {
        let r = try ImageInspector.inspect(u)
        switch r.format {
        case .payload: return try payload(PayloadImage(FileReader(u)), url: u, entry: nil)
        case .zip:
            let l = try await ProcessRunner.run(zipinfo, ["-l", u.path], timeout: 60)
            guard l.status == 0 else { throw MDError("The archive is damaged or incomplete") }
            let entries = parseListing(l.text)
            if let (name, _) = entries.first(where: { ($0.0 as NSString).lastPathComponent == "payload.bin" }) {
                let head = try ProcessRunner.prefix(unzip, ["-p", u.path, escape(name)], limit: 32 << 20)
                return try payload(PayloadImage(DataReader(head)), url: u, entry: name)
            }
            let images = entries.filter { ["img", "raw", "qcow2"].contains(($0.0 as NSString).pathExtension.lowercased()) }
            if images.isEmpty {
                if entries.contains(where: { $0.0.hasSuffix(".zip") }) { throw MDError("The images are in another zip inside this one. Unzip it and import that.") }
                if entries.contains(where: { $0.0.hasSuffix(".new.dat.br") }) { throw MDError("This is a block-based OTA (.new.dat.br), which MetalDroid can't unpack. Convert it to .img files first.") }
                throw MDError("No images or payload.bin found in this archive")
            }
            return try images.map { name, size in
                let head = try ProcessRunner.prefix(unzip, ["-p", u.path, escape(name)], limit: 1 << 20)
                return ImportItem(report: peek(head, name: (name as NSString).lastPathComponent, size: size), source: .zip(u, entry: name))
            }
        default:
            guard r.content != .unknown else { throw MDError("This isn't an Android image format MetalDroid recognizes") }
            return [ImportItem(report: r, source: .file(u))]
        }
    }

    private static func payload(_ p: PayloadImage, url: URL, entry: String?) throws -> [ImportItem] {
        guard !p.isIncremental else { throw MDError("This is an incremental OTA, which only patches an installed phone. Download the full OTA package.") }
        return p.partitions.map {
            var r = ImageReport(name: $0.name, format: .payload, content: .unknown, size: $0.size)
            r.content = guess($0.name)
            return ImportItem(report: r, source: .payload(url, zipEntry: entry, partition: $0.name))
        }
    }

    /// What the name says, for data that isn't unpacked yet.
    private static func guess(_ name: String) -> ImageContent {
        switch ImageInspector.baseName(name) {
        case "boot", "init_boot", "recovery": .boot
        case "vendor_boot": .vendorBoot
        case "super": .superPartition
        case "dtbo": .dtbo
        case let n where n.hasPrefix("vbmeta"): .vbmeta
        default: .unknown
        }
    }

    private static func peek(_ head: Data, name: String, size: Int64) -> ImageReport {
        if let r = try? ImageInspector.inspect(DataReader(head), name: name, scanArchitecture: false), r.format != .sparse, r.content != .unknown {
            var r = r
            if r.format == .raw { r.size = size }
            return r
        }
        var r = ImageReport(name: name, format: .raw, content: guess(name), size: size)
        if head.hasBytes(SparseReader.magic) {
            r.format = .sparse
            if let b: UInt32 = try? head.le(12), let n: UInt32 = try? head.le(16) { r.size = Int64(b) * Int64(n) }
        }
        return r
    }

    /// zipinfo -l lines: perms version os SIZE type csize method date time name
    static func parseListing(_ s: String) -> [(String, Int64)] {
        s.split(whereSeparator: \.isNewline).compactMap { l in
            let f = l.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: true)
            guard f.count == 10, let size = Int64(f[3]), "-?l".contains(f[0].first ?? " "), !f[9].hasSuffix("/"),
                  // macOS stores file metadata next to the real files.
                  !(String(f[9]) as NSString).lastPathComponent.hasPrefix("._") else { return nil }
            return (String(f[9]), size)
        }
    }
    /// unzip treats entry names as patterns.
    private static func escape(_ s: String) -> String {
        s.reduce(into: "") { if "[]*?\\".contains($1) { $0 += "\\" }; $0.append($1) }
    }

    public static func assess(_ reports: [ImageReport]) -> [Finding] {
        guard !reports.isEmpty else { return [] }
        var out: [Finding] = []
        var names = Set(reports.map(\.partitionName))
        for r in reports { names.formUnion(r.partitions.map(ImageInspector.baseName)) }
        for r in reports where [.x86, .arm32].contains(r.architecture) {
            out.append(.init(.blocking, "\(r.name) contains \(r.architecture.rawValue) code. Apple Silicon can only virtualize ARM64."))
        }
        let unverified = reports.filter { $0.architecture == .unverified && [.superPartition, .ext4, .erofs, .gptDisk].contains($0.content) }
        if !unverified.isEmpty {
            out.append(.init(.info, "Couldn't confirm the architecture of \(unverified.map(\.name).joined(separator: ", ")). Compressed images often hide it."))
        }
        if reports.contains(where: { $0.content == .gptDisk }) { return out }
        if !names.isDisjoint(with: phoneMarkers) {
            out.append(.init(.warning, "This is firmware for a physical phone. Its kernel and vendor partitions need that phone's chip and won't start in a VM. Use only its system-side partitions, on top of a virtual-device base."))
        }
        // GSIs are usually named after their build, so go by content rather than file name.
        if let g = looseSystem(reports) {
            names.insert("system")
            out.append(.init(.info, "\(g.name) will be used as the system partition."))
        }
        let hasSystem = names.contains("system") || names.contains("super")
        if hasSystem && names.isDisjoint(with: ["vendor", "super"]) {
            out.append(.init(.warning, "There's no vendor partition here. Add this to a VM that already has a virtual-device super image."))
        }
        if names.isDisjoint(with: ["boot"]) && !reports.contains(where: { $0.content == .kernel }) {
            out.append(.init(.warning, "There's no kernel here. The VM needs one from a virtual-device image, such as Cuttlefish."))
        }
        return out
    }

    /// A lone filesystem image under some other name, with nothing else that could supply system.
    static func looseSystem(_ reports: [ImageReport]) -> ImageReport? {
        guard !reports.contains(where: { ["super", "system"].contains($0.partitionName) || $0.content == .superPartition }) else { return nil }
        let loose = reports.filter { [.ext4, .erofs].contains($0.content) && !BootPlanner.isLogical($0.partitionName) }
        return loose.count == 1 ? loose[0] : nil
    }

    /// Partitions safe to layer onto an existing virtual device: everything but hardware support.
    public static func isSystemSide(_ item: ImportItem) -> Bool {
        let n = item.partition
        if ["system", "system_ext", "product", "mi_ext"].contains(n) || n.hasPrefix("my_") { return true }
        return [.ext4, .erofs].contains(item.report.content) && !BootPlanner.isLogical(n)
    }

    /// Copies the selected items and returns the profile with them attached.
    public static func run(_ items: [ImportItem], into p: VMProfile, imagesDir: URL,
                           progress: @escaping @Sendable (String) -> Void) async throws -> VMProfile {
        var p = p
        let items = items.filter(\.selected)
        guard !items.isEmpty else { throw MDError("Choose at least one image to import") }
        let need = items.reduce(Int64(0)) { $0 + $1.report.size }
        if let free = try imagesDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           free < need {
            throw MDError("Not enough disk space. These images need up to \(formatBytes(need)), and \(formatBytes(free)) is free.")
        }
        let dir = imagesDir.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            var payloadFile: (URL, PayloadImage)?
            var used = Set<String>()
            let system = looseSystem(items.map(\.report))?.name
            for item in items {
                try Task.checkCancellation()
                progress("Importing \(item.report.name)")
                let name = item.report.name == system ? "system" : item.partition
                guard used.insert(name).inserted else { throw MDError("Two of the selected images are for the \(name) partition. Choose one.") }
                let safe = name.replacingOccurrences(of: "/", with: "_")
                let dest = dir.appendingPathComponent(safe + (item.report.format == .qcow2 ? ".qcow2" : ".img"))
                switch item.source {
                case .file(let u): try store(u, dest)
                case .zip(let z, let entry):
                    let tmp = dir.appendingPathComponent(".extracting")
                    let r = try await ProcessRunner.run(unzip, ["-p", z.path, escape(entry)], timeout: nil, outputTo: tmp)
                    guard r.status == 0 else { throw MDError("Can't extract \(entry): \(r.errorText)") }
                    try store(tmp, dest)
                    try FileManager.default.removeItem(at: tmp)
                case .payload(let u, let entry, let part):
                    if payloadFile == nil {
                        var file = u
                        if let entry {
                            progress("Unpacking payload.bin")
                            file = dir.appendingPathComponent(".payload.bin")
                            let r = try await ProcessRunner.run(unzip, ["-p", u.path, escape(entry)], timeout: nil, outputTo: file)
                            guard r.status == 0 else { throw MDError("Can't extract payload.bin: \(r.errorText)") }
                        }
                        payloadFile = (file, try PayloadImage(FileReader(file)))
                    }
                    guard let pl = payloadFile?.1, let q = pl.partitions.first(where: { $0.name == part }) else { throw MDError("\(part) is missing from payload.bin") }
                    try pl.extract(q, to: dest)
                }
                // Check the unpacked data itself; names and zip prefixes were only a guess.
                let real = try ImageInspector.inspect(dest, scanArchitecture: false)
                switch real.content {
                case .kernel: p.boot.kernelPath = dest.path
                case .ramdisk: p.boot.ramdiskPath = dest.path
                case .gptDisk: p.images.diskPath = dest.path
                default: p.images.partitions[name] = dest.path
                }
            }
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(".payload.bin"))
            return p
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
    }

    private static func store(_ from: URL, _ to: URL) throws {
        let r = try ImageOpener.open(from)
        if r is SparseReader { try SparseFileWriter.copy(r, to: to) } else { try VMDisks.clone(from, to: to) }
    }
}
