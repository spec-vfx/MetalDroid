import Foundation

public struct Finding: Hashable, Sendable, Identifiable {
    public enum Level: Int, Sendable { case info, warning, blocking }
    public let level: Level, text: String
    public var id: String { text }
    public init(_ l: Level, _ t: String) { level = l; text = t }
}

public struct DiskAttachment: Equatable, Sendable {
    public let url: URL, format: String
    public init(url: URL, format: String = "raw") { self.url = url; self.format = format }
}

/// Everything a backend needs, with all formats already resolved.
public struct PreparedBoot: Sendable {
    public var mode: BootMode
    public var kernel: URL?
    public var ramdisk: URL?
    public var dtb: URL?
    public var cmdline: String
    public var disks: [DiskAttachment]
    public var directory: URL
    /// Extra /dev/hvc* ports the device's services insist on, and the ones MetalDroid talks to.
    public var consoles = 0
    public var logcatConsole: Int?
    public var sensorConsoles: (control: Int, data: Int)?
    /// Unconnected network cards to put before the working one. Cuttlefish gives its first to the modem and
    /// keeps its second from apps, so only the third is a normal connection.
    public var placeholderNICs = 0
    var connectedConsoles: Set<Int> { Set([logcatConsole, sensorConsoles?.control, sensorConsoles?.data].compactMap { $0 }) }
    public init(mode: BootMode, kernel: URL? = nil, ramdisk: URL? = nil, dtb: URL? = nil,
                cmdline: String = "", disks: [DiskAttachment] = [], directory: URL) {
        self.mode = mode; self.kernel = kernel; self.ramdisk = ramdisk; self.dtb = dtb
        self.cmdline = cmdline; self.disks = disks; self.directory = directory
    }
}

public struct BootPlanner: Sendable {
    /// Partitions that live inside super rather than directly on the disk.
    public static func isLogical(_ name: String) -> Bool {
        ["system", "system_ext", "system_dlkm", "product", "vendor", "vendor_dlkm", "odm", "odm_dlkm", "mi_ext"].contains(name)
            || name.hasPrefix("my_")
    }
    static let bootChain: Set = ["boot", "init_boot", "vendor_boot", "dtbo", "vbmeta", "vbmeta_system", "vbmeta_vendor"]

    let tools: ToolLocator
    public init(tools: ToolLocator) { self.tools = tools }

    /// Problems that can be seen without booting.
    public static func check(_ p: VMProfile, tools: ToolLocator) -> [Finding] {
        var out: [Finding] = []
        let img = p.images, fm = FileManager.default
        for path in [img.diskPath, p.boot.kernelPath, p.boot.ramdiskPath, p.boot.dtbPath, p.boot.patchedBootImagePath]
            .compactMap({ $0 }) + img.partitions.values.sorted() where !fm.fileExists(atPath: path) {
            out.append(.init(.blocking, "Missing file: \(path)"))
        }
        if img.isEmpty { out.append(.init(.blocking, "No images yet. Import a ROM to get started.")) }
        switch p.boot.mode {
        case .efi:
            if !img.isEmpty, img.diskPath == nil {
                out.append(.init(.blocking, "UEFI boot needs a complete disk image, not separate partitions."))
            }
        case .directKernel where !img.isEmpty:
            let parts = Set(img.partitions.keys)
            if p.boot.kernelPath == nil && !parts.contains("boot") {
                out.append(.init(.blocking, "No kernel. Add a boot.img from a virtual device, or choose a kernel file."))
            }
            if p.boot.ramdiskPath == nil && parts.isDisjoint(with: ["boot", "init_boot", "vendor_boot"]) {
                out.append(.init(.blocking, "No ramdisk. Add init_boot and vendor_boot images, or choose a ramdisk file."))
            }
            if img.diskPath == nil, !parts.contains("super") {
                let missing = ["system", "vendor"].filter { !parts.contains($0) }
                if !missing.isEmpty {
                    out.append(.init(.blocking, "No \(missing.joined(separator: " or ")) partition. Add a super image from a virtual device."))
                }
            }
            if img.diskPath != nil, !parts.isEmpty, !parts.isSubset(of: ["boot", "init_boot", "vendor_boot"]) {
                out.append(.init(.warning, "The complete disk image is used as is. Of the separate partitions, only the boot images are read."))
            }
            if p.boot.rootHook != .none && p.boot.patchedBootImagePath == nil {
                out.append(.init(.blocking, "\(p.boot.rootHook.title) is on, but no patched boot image is chosen."))
            }
        default: break
        }
        let per = p.peripherals
        switch p.backend {
        case .virtualization:
            if p.boot.renderer != .software {
                out.append(.init(.warning, "Virtualization.framework gives Linux guests a 2D display only. Android will render in software."))
            }
            if per.network == .bridged {
                out.append(.init(.blocking, "Bridged networking here needs an entitlement that Apple grants per developer. Use NAT."))
            }
            if p.boot.dtbPath != nil { out.append(.init(.warning, "Virtualization.framework ignores custom device trees.")) }
            if let d = img.diskPath, isQcow2(d), tools.locate(.qemuImg) == nil {
                out.append(.init(.blocking, "This QCOW2 disk must be converted first, which needs qemu-img. Install it with: brew install qemu"))
            }
        case .qemu:
            if tools.locate(.qemu) == nil {
                out.append(.init(.blocking, "qemu-system-aarch64 isn't installed. Install it with: brew install qemu"))
            }
            if per.network == .bridged {
                out.append(.init(.warning, "macOS only lets QEMU use bridged networking when it runs as root, so this boot will probably fail."))
            }
            let drawing = p.resolved(with: tools.engine).boot.renderer
            if drawing != .gpu, p.boot.renderer != .software {
                out.append(.init(.warning, "Drawing on the Mac's GPU needs Google's Android Emulator (from Android Studio's SDK Manager) and MetalDroid's QEMU build (scripts/engine.sh)."))
            }
            if drawing != .gpu, p.display.refreshRate > 60 {
                out.append(.init(.warning, "Without the Mac GPU renderer, QEMU delivers about 30 frames per second to MetalDroid's viewport. The 120 Hz setting only affects how they are presented."))
            }
        }
        if per.webcam { out.append(.init(.warning, "Neither backend can pass a webcam to the guest.")) }
        if per.adbEnabled && tools.locate(.adb) == nil {
            out.append(.init(.warning, "adb isn't installed, so MetalDroid can't tell when Android finishes booting."))
        }
        if p.compute.memoryMB > HostLimits.memoryMB * 3 / 4 {
            out.append(.init(.warning, "This VM takes most of your Mac's memory."))
        }
        return out.sorted { $0.level.rawValue > $1.level.rawValue }
    }

    static func isQcow2(_ path: String) -> Bool {
        (try? FileReader(URL(fileURLWithPath: path)).read(0, 4).hasBytes([0x51, 0x46, 0x49, 0xFB])) ?? false
    }

    // MARK: Preparation

    public func prepare(_ profile: VMProfile, in dir: URL, log: @escaping @Sendable (String) -> Void) async throws -> PreparedBoot {
        let p = profile.resolved(with: tools.engine)
        if let b = Self.check(p, tools: tools).first(where: { $0.level == .blocking }) { throw MDError(b.text) }
        let disks = try VMDisks(root: dir)
        let direct = p.boot.mode == .directKernel
        // Only MetalDroid's own copy is ever changed, never a file the user points at.
        let own = dir.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Images").standardizedFileURL.path + "/"
        if p.presetID == "coloros17", let f = p.images.partitions["system"], URL(fileURLWithPath: f).standardizedFileURL.path.hasPrefix(own) {
            // Changes the imported copy, so the disk below is rebuilt once. Later boots find nothing to do.
            do { for f in try await ColorOSPort.adapt(URL(fileURLWithPath: f), log: log) { log("Adapted \(f) for a VM.") } }
            catch is CancellationError { throw CancellationError() }
            catch { log("Couldn't adapt ColorOS for a VM, so it will start slowly: \(error.localizedDescription)") }
        }
        let slotted = try prepareSlotCheck(p)
        let system = try await prepareSystemDisk(p, disks, slotted: slotted, log: log)
        // Whole-disk images may bring their own metadata partition; a second one would clash.
        let hasMetadata = try p.images.diskPath != nil && system.format == "raw"
            && GPTDisk.read(FileReader(system.url)).contains { $0.name == "metadata" }
        try disks.ensureUserdata(gigabytes: p.compute.userdataGB, partitioned: direct, metadata: !hasMetadata)
        let attachments = [system, DiskAttachment(url: disks.userdata)]
        guard direct else { return PreparedBoot(mode: .efi, disks: attachments, directory: dir) }

        // Kernel
        let boot = try bootImage(p, "boot")
        let vendor = try bootImage(p, "vendor_boot")
        let patched = try p.boot.rootHook == .none ? nil : p.boot.patchedBootImagePath.map { try loadBoot($0) }
        var kernel: Data
        if let k = p.boot.kernelPath { kernel = try Data(contentsOf: URL(fileURLWithPath: k)) }
        else if let k = patched?.kernel, !k.isEmpty { kernel = k }
        else { kernel = boot?.kernel ?? Data() }
        kernel = try Unpack.any(kernel)
        guard ImageInspector.kernelArch(kernel) == .arm64 else { throw MDError("The kernel is not an ARM64 Linux image.") }

        // Ramdisk: every piece is expanded first, because the kernel can't mix compressed and plain archives.
        var pieces: [Data] = []
        if let r = p.boot.ramdiskPath { pieces = [try Data(contentsOf: URL(fileURLWithPath: r))] }
        else {
            let generic = try patched?.ramdisk ?? bootImage(p, "init_boot")?.ramdisk ?? boot?.ramdisk
            pieces = [vendor?.ramdisk, generic].compactMap { $0 }.filter { !$0.isEmpty }
        }
        guard !pieces.isEmpty else { throw MDError("The boot images contain no ramdisk.") }
        let props = PropertyGenerator.buildProp(p)
        try props.write(to: dir.appendingPathComponent("build.prop"), atomically: true, encoding: .utf8)
        var ramdisk = Data()
        for piece in pieces {
            let d = try Unpack.any(piece)
            guard d.hasMagic("070701") else { throw MDError("The ramdisk uses a format MetalDroid can't read.") }
            ramdisk.append(d); ramdisk.pad(to: 4)
        }
        let fstabs = Cpio.entries(ramdisk).filter { ($0.name as NSString).lastPathComponent.hasPrefix("fstab.") }
        // Files in a later archive replace earlier ones with the same name.
        let moved = fstabs.compactMap { f in Self.portableFstab(f.data).map { (f.name, $0) } }
        if !moved.isEmpty {
            ramdisk.append(Cpio.archive(moved))
            log("Rewrote bus-specific partition paths in \(moved.map(\.0).joined(separator: ", ")).")
        }
        if p.boot.bypassAVB {
            ramdisk.append(Cpio.archive([("force_debuggable", Data()), ("adb_debug.prop", Data(props.utf8))]))
        } else {
            log("Property overrides are not applied, because init only accepts them with verified boot bypassed.")
        }

        // Parameters
        var params = PropertyGenerator.bootParameters(p, slotted: slotted, vendorBoot: vendor != nil,
                                                      bootDevices: Self.bootDevices(p.backend))
        let base = [boot?.cmdline, vendor?.cmdline].compactMap { $0 }.joined(separator: " ")
        let extra = PropertyGenerator.splitArguments(p.boot.extraCmdline)
        let given = PropertyGenerator.splitArguments(base + " " + (vendor?.bootconfig ?? "")).boot.merging(extra.boot) { $1 }
        let names = fstabs.map { ($0.name as NSString).lastPathComponent }
        if let hw = given["hardware"] ?? Self.hardwareName(fstabs.map(\.name)) {
            params["hardware"] = hw
            params.merge(PropertyGenerator.launcherParameters(hardware: hw, renderer: p.boot.renderer)) { $1 }
            if given["fstab_suffix"] == nil, let f = Self.fstabSuffix(names, hardware: hw) {
                params["fstab_suffix"] = f
                log("Using fstab.\(f). The image has \(Set(names).count) and leaves the choice to its launcher.")
            }
        }
        params.merge(extra.boot) { $1 }
        var cmdline = [base, p.backend == .qemu ? "console=ttyAMA0 earlycon=pl011,mmio32,0x9000000" : "console=hvc0",
                       // panic=0 keeps a crash on screen instead of rebooting forever.
                       // Later parameters win, so this also quiets what the image asks for.
                       p.boot.detailedLog ? "loglevel=7 printk.devkmsg=on panic=0" : "loglevel=4 audit=0 panic=0"]
        if let v = vendor, v.version >= 4 {
            // Repeating a key in bootconfig is a parse error, so ours replace the image's.
            var keys = Set<String>(), lines: [String] = []
            for (k, v) in params.sorted(by: { $0.key < $1.key }) { lines.append("androidboot.\(k)=\(v)"); keys.insert("androidboot.\(k)") }
            for l in v.bootconfig.split(whereSeparator: \.isNewline) {
                let k = l.prefix { $0 != "=" && $0 != " " }
                if keys.insert(String(k)).inserted { lines.append(String(l)) }
            }
            ramdisk = BootConfigTrailer.append(lines.joined(separator: "\n") + "\n", to: ramdisk)
            cmdline.append("bootconfig")
        } else {
            cmdline += params.sorted { $0.key < $1.key }.map { "androidboot.\($0.key)=\($0.value)" }
        }
        cmdline.append(extra.rest)
        let line = cmdline.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard line.utf8.count < 2048 else { throw MDError("The kernel command line is longer than the 2047 bytes ARM64 allows.") }

        let kURL = dir.appendingPathComponent("kernel"), rURL = dir.appendingPathComponent("ramdisk")
        try kernel.write(to: kURL); try ramdisk.write(to: rURL)
        let screen = p.screen
        if screen != p.display { log("Screen scaled from \(p.display.width)x\(p.display.height) to \(screen.width)x\(screen.height), the tallest QEMU can show.") }
        log("Kernel command line: \(line)")
        var prepared = PreparedBoot(mode: .directKernel, kernel: kURL, ramdisk: rURL,
                            dtb: p.boot.dtbPath.map { URL(fileURLWithPath: $0) }, cmdline: line,
                            disks: attachments, directory: dir)
        if params["hardware"] == "cutf_cvm" { prepared.consoles = 20; if p.boot.detailedLog { prepared.logcatConsole = 2 }; prepared.sensorConsoles = (18, 19); prepared.placeholderNICs = 2 }
        return prepared
    }

    /// Platform device that owns the virtio disks; init only trusts partitions found under it.
    static func bootDevices(_ b: BackendKind) -> String { b == .qemu ? "4010000000.pcie" : "40000000.pci" }

    /// nil when init will find fstab.<hardware> by itself.
    static func fstabSuffix(_ names: [String], hardware: String) -> String? {
        guard !names.isEmpty, !names.contains("fstab." + hardware) else { return nil }
        let all = Set(names).sorted().map { String($0.dropFirst(6)) }
        // ext4 with CTS needs the fewest kernel features.
        return all.first { $0.contains("ext4") && $0.contains("cts") } ?? all.first
    }

    static func hardwareName(_ fstabs: [String]) -> String? {
        (fstabs.first { $0.hasPrefix("first_stage_ramdisk/") } ?? fstabs.first).map { ($0 as NSString).pathExtension }
    }

    /// /dev/block/platform/<some other machine's bus>/by-name/x -> /dev/block/by-name/x; nil if nothing changes.
    static func portableFstab(_ d: Data) -> Data? {
        let old = String(decoding: d, as: UTF8.self)
        let new = old.replacingOccurrences(of: "/dev/block/platform/[^ \t]+/by-name/", with: "/dev/block/by-name/", options: .regularExpression)
        return new == old ? nil : Data(new.utf8)
    }

    private func loadBoot(_ path: String) throws -> BootImage {
        let r = try ImageOpener.open(URL(fileURLWithPath: path))
        guard r.size < 512 << 20 else { throw MDError("\((path as NSString).lastPathComponent) is too large to be a boot image") }
        return try BootImage(try r.read(0, Int(r.size)))
    }
    private func bootImage(_ p: VMProfile, _ name: String) throws -> BootImage? {
        try p.images.partitions[name].map { try loadBoot($0) }
    }

    private func prepareSlotCheck(_ p: VMProfile) throws -> Bool {
        if let s = p.images.partitions["super"] {
            return try SuperImage(ImageOpener.open(URL(fileURLWithPath: s))).partitions.contains { $0.name.hasSuffix("_a") }
        }
        if let d = p.images.diskPath {
            guard !Self.isQcow2(d) else { return false }
            let r = try ImageOpener.open(URL(fileURLWithPath: d))
            return ((try? GPTDisk.read(r)) ?? []).contains { $0.name.hasSuffix("_a") }
        }
        return p.images.partitions["init_boot"] != nil || p.images.partitions["vendor_boot"] != nil
    }

    private func prepareSystemDisk(_ p: VMProfile, _ d: VMDisks, slotted: Bool, log: @escaping @Sendable (String) -> Void) async throws -> DiskAttachment {
        let fm = FileManager.default
        let sources = p.images.diskPath.map { ["disk": $0] } ?? p.images.partitions
        let stamp = try (["v3 avb=\(p.boot.bypassAVB) backend=\(p.images.diskPath == nil ? "any" : p.backend.rawValue)"]
            + sources.sorted { $0.key < $1.key }.map { name, path in
                let a = try fm.attributesOfItem(atPath: path)
                return "\(name) \(path) \(a[.size] ?? 0) \((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
            }).joined(separator: "\n")
        let existing = [DiskAttachment(url: d.systemQcow2, format: "qcow2"), DiskAttachment(url: d.system)]
            .first { fm.fileExists(atPath: $0.url.path) }
        if let existing, (try? String(contentsOf: d.stamp, encoding: .utf8)) == stamp { return existing }

        log(existing == nil ? "Building the VM disk." : "Source images changed. Rebuilding the VM disk.")
        let tmp = d.disks.appendingPathComponent("building.img")
        try? fm.removeItem(at: tmp)
        defer { try? fm.removeItem(at: tmp) }
        var out = d.system, format = "raw"
        if let path = p.images.diskPath {
            let src = URL(fileURLWithPath: path)
            if Self.isQcow2(path), p.backend == .qemu {
                try VMDisks.clone(src, to: tmp); out = d.systemQcow2; format = "qcow2"
            } else if Self.isQcow2(path) {
                log("Converting QCOW2 to raw.")
                let r = try await ProcessRunner.run(try tools.require(.qemuImg), ["convert", "-O", "raw", src.path, tmp.path], timeout: nil)
                guard r.status == 0 else { throw MDError("qemu-img failed: \(r.errorText)") }
            } else {
                let r = try ImageOpener.open(src)
                if r is SparseReader || r.size % 512 != 0 {
                    try SparseFileWriter(tmp, size: alignUp(r.size, 512)).copy(r, to: 0)
                } else { try VMDisks.clone(src, to: tmp) }
            }
        } else {
            let entries = try Self.diskEntries(p, slotted: slotted)
            log("Partitions: " + entries.map(\.name).joined(separator: ", "))
            let need = entries.reduce(Int64(0)) { $0 + $1.size }
            if let free = try? d.disks.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage, free < need {
                throw MDError("Not enough disk space. This VM's disk can take \(formatBytes(need)), and \(formatBytes(free)) is free.")
            }
            nonisolated(unsafe) var reported = 0
            try GPTDisk.write(entries, to: tmp) { f in
                let pct = Int(f * 10) * 10
                if pct > reported { reported = pct; log("Copied \(pct)% of image data.") }
            }
        }
        for u in [d.system, d.systemQcow2, d.stamp] { try? fm.removeItem(at: u) }
        try fm.moveItem(at: tmp, to: out)
        try stamp.write(to: d.stamp, atomically: true, encoding: .utf8)
        return DiskAttachment(url: out, format: format)
    }

    /// Final partition list: logical images merged into super, slots named, vbmeta patched.
    static func diskEntries(_ p: VMProfile, slotted: Bool) throws -> [GPTDisk.Entry] {
        let suffix = slotted ? "_a" : ""
        // userdata and metadata live on the VM's own data disk.
        var parts = try p.images.partitions.filter { !["userdata", "metadata"].contains($0.key) }.mapValues { try ImageOpener.open(URL(fileURLWithPath: $0)) }
        let logical = parts.filter { isLogical($0.key) }
        if !logical.isEmpty {
            var merged: [(String, BlockReader)] = try parts["super"].map {
                try SuperImage($0).partitions.filter { $0.reader.size > 0 }.map { ($0.name, $0.reader) }
            } ?? []
            for (name, r) in logical.sorted(by: { $0.key < $1.key }) {
                parts[name] = nil
                if let i = merged.firstIndex(where: { $0.0 == name + suffix }) { merged[i].1 = r }
                else { merged.append((name + suffix, r)) }
            }
            parts["super"] = try SuperImage.build(merged.map { .init(name: $0.0, reader: $0.1) })
        }
        if p.boot.bypassAVB {
            for name in parts.keys where name.hasPrefix("vbmeta") {
                let r = parts[name]!
                guard r.size < 1 << 24 else { continue }
                parts[name] = DataReader(try VBMeta.disablingVerification(try r.read(0, Int(r.size))))
            }
        }
        var entries = parts.sorted { $0.key < $1.key }.map { name, r in
            GPTDisk.Entry(name: bootChain.contains(name) || name.hasPrefix("vbmeta") || name == "pvmfw" ? name + suffix : name, reader: r)
        }
        // Phones have these, but no image ships them. Android won't finish booting without the frp its properties name.
        for name in ["misc", "frp"] where parts[name] == nil { entries.append(.init(name: name, blank: 1 << 20)) }
        return entries
    }
}
