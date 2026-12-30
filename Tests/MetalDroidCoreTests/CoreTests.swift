import Compression
import CryptoKit
import Foundation
import Testing
@testable import MetalDroidCore

func tempDir() throws -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("md-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}
func bytes(_ n: Int, seed: UInt8 = 1) -> Data { Data((0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) }) }
let noTools = ToolLocator(overrides: Dictionary(uniqueKeysWithValues: Tool.allCases.map { ($0.rawValue, "/nonexistent") }))
func ext4(_ n: Int = 1 << 20) -> Data { var d = Data(count: n); d[1080] = 0x53; d[1081] = 0xEF; return d }

func bootV4(kernel: Data, ramdisk: Data) -> Data {
    var d = Data("ANDROID!".utf8)
    for v in [UInt32(kernel.count), UInt32(ramdisk.count), 0, 1584, 0, 0, 0, 0, 4] { d.put(v) }
    d.putPadded("", 1536); d.pad(to: 4096)
    d.append(kernel); d.pad(to: 4096); d.append(ramdisk); d.pad(to: 4096)
    return d
}
func vendorBootV4(ramdisk: Data, recovery: Data, cmdline: String, bootconfig: String) -> Data {
    var d = Data("VNDRBOOT".utf8)
    for v in [UInt32(4), 4096, 0, 0, UInt32(ramdisk.count + recovery.count)] { d.put(v) }
    d.putPadded(cmdline, 2048); d.put(UInt32(0)); d.putPadded("", 16); d.put(UInt32(2128)); d.put(UInt32(0)); d.put(UInt64(0))
    for v in [UInt32(216), 2, 108, UInt32(bootconfig.utf8.count)] { d.put(v) }
    d.pad(to: 4096)
    d.append(ramdisk + recovery); d.pad(to: 4096)
    for (size, off, type) in [(ramdisk.count, 0, 1), (recovery.count, ramdisk.count, 2)] {
        d.put(UInt32(size)); d.put(UInt32(off)); d.put(UInt32(type)); d.append(Data(count: 96))
    }
    d.pad(to: 4096); d.append(Data(bootconfig.utf8)); d.pad(to: 4096)
    return d
}
func arm64Kernel() -> Data { var d = bytes(4096); d.replaceSubrange(56..<60, with: Data("ARM\u{64}".utf8)); return d }

@Suite struct ModelTests {
    @Test func profileRoundTrips() throws {
        var p = VMProfile()
        p.name = "Tëst"; p.boot.renderer = .moltenVK; p.images.partitions = ["super": "/a b/super.img"]
        p.properties = ["ro.product.model": "X"]; p.boot.kernelPath = "/k"
        #expect(try ProfileCoding.decode(ProfileCoding.encode(p)) == p)
    }
    @Test func missingKeysTakeDefaults() throws {
        let p = try ProfileCoding.decode(Data(#"{"name":"Old","compute":{"cpuCores":7}}"#.utf8))
        #expect(p.name == "Old" && p.compute.cpuCores == 7 && p.compute.memoryMB == 4096)
    }
    @Test func wrongTypesAreRejected() {
        #expect(throws: (any Error).self) { try ProfileCoding.decode(Data(#"{"compute":{"cpuCores":"many"}}"#.utf8)) }
    }
    @Test func presetsLoad() {
        #expect(OEMPreset.all.map(\.id) == ["coloros17", "hyperos4", "aosp17", "custom"])
        let c = OEMPreset.named("coloros17")!.makeProfile()
        #expect(c.display.refreshRate == 120 && c.boot.selinuxPermissive && c.presetID == "coloros17")
        #expect(c.compute.cpuCores <= HostLimits.maxCores)
    }
    @Test func storeReportsBadFiles() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try ProfileStore(root: dir)
        let p = VMProfile(); try s.save(p)
        try Data("{".utf8).write(to: s.profilesDir.appendingPathComponent("bad.json"))
        let r = s.loadAll()
        #expect(r.profiles == [p] && r.errors.count == 1)
    }
}

@Suite struct ImageTests {
    @Test func sparseExpands() throws {
        var d = Data(SparseReader.magic)
        d.put(UInt16(1)); d.put(UInt16(0)); d.put(UInt16(28)); d.put(UInt16(12))
        for v in [UInt32(4096), 4, 3, 0] { d.put(v) }
        let raw = bytes(4096)
        d.put(UInt16(0xCAC1)); d.put(UInt16(0)); d.put(UInt32(1)); d.put(UInt32(12 + 4096)); d.append(raw)
        d.put(UInt16(0xCAC3)); d.put(UInt16(0)); d.put(UInt32(2)); d.put(UInt32(12))
        d.put(UInt16(0xCAC2)); d.put(UInt16(0)); d.put(UInt32(1)); d.put(UInt32(16)); d.append(Data([1, 2, 3, 4]))
        let r = try SparseReader(DataReader(d))
        #expect(r.size == 16384)
        #expect(try r.read(0, 4096) == raw)
        #expect(try r.read(4096, 8192).isAllZero)
        #expect(try r.read(12289, 4) == Data([2, 3, 4, 1]))
        #expect(throws: (any Error).self) { try SparseReader(DataReader(d.prefix(3000))) }
    }
    @Test func superRoundTrips() throws {
        let sys = bytes(300_000), ven = bytes(5000, seed: 9)
        let img = try SuperImage.build([.init(name: "system_a", reader: DataReader(sys)), .init(name: "vendor_a", reader: DataReader(ven)),
                                        .init(name: "system_b", reader: DataReader(Data()))])
        let back = try SuperImage(img)
        #expect(back.partitions.map(\.name) == ["system_a", "vendor_a", "system_b"])
        #expect(try back.partitions[0].reader.read(0, sys.count) == sys)
        #expect(try back.partitions[1].reader.read(0, ven.count) == ven)
        #expect(back.partitions[2].reader.size == 0)
        #expect(try ImageInspector.inspect(img, name: "super.img").partitions == ["system_a", "vendor_a"])
    }
    @Test func superRejectsCorruption() throws {
        let r = try SuperImage.build([.init(name: "system", reader: DataReader(bytes(5000)))])
        var d = try r.read(0, Int(r.size))
        d[4096 + 41] ^= 1; d[8192 + 41] ^= 1
        #expect(throws: (any Error).self) { try SuperImage(DataReader(d)) }
    }
    @Test func gptRoundTrips() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let u = dir.appendingPathComponent("d.img"), body = bytes(70_000)
        try GPTDisk.write([.init(name: "super", reader: DataReader(body)), .init(name: "metadata", blank: 1 << 20)], to: u)
        let r = try FileReader(u), f = try GPTDisk.read(r)
        #expect(f.map(\.name) == ["super", "metadata"])
        #expect(try r.read(f[0].offset, body.count) == body)
    }
    @Test func bootImagesParse() throws {
        let k = arm64Kernel(), rd = Cpio.archive([("init", bytes(100))])
        let b = try BootImage(bootV4(kernel: k, ramdisk: rd))
        #expect(b.kernel == k && b.ramdisk == rd && b.version == 4)
        let v = try BootImage(vendorBootV4(ramdisk: rd, recovery: bytes(64), cmdline: "a=b", bootconfig: "androidboot.x=1\n"))
        #expect(v.ramdisk == rd && v.cmdline == "a=b" && v.bootconfig == "androidboot.x=1")
        #expect(throws: (any Error).self) { try BootImage(bootV4(kernel: k, ramdisk: rd).prefix(5000)) }
    }
    @Test func decompressesLZ4LegacyAndGzip() throws {
        let src = bytes(200_000)
        var out = [UInt8](repeating: 0, count: 300_000)
        let n = src.withUnsafeBytes { compression_encode_buffer(&out, out.count, $0.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_LZ4_RAW) }
        var one = Data([0x02, 0x21, 0x4C, 0x18]); one.put(UInt32(n)); one.append(contentsOf: out[0..<n])
        #expect(try Unpack.any(one) == src)
        #expect(try Unpack.any(one + one) == src + src)
        let z = src.withUnsafeBytes { compression_encode_buffer(&out, out.count, $0.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB) }
        let gz = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3]) + Data(out[0..<z]) + Data(count: 8)
        #expect(try Unpack.any(gz) == src)
    }
    @Test func cpioIsReadableByTheSystem() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("a.cpio")
        try Cpio.archive([("adb_debug.prop", Data("a=b\n".utf8)), ("force_debuggable", Data())]).write(to: f)
        let r = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/bsdtar"), ["-xOf", f.path, "adb_debug.prop"])
        #expect(r.text == "a=b\n")
    }
    @Test func vbmetaFlags() throws {
        var d = Data("AVB0".utf8); d.append(Data(count: 4092))
        #expect(try VBMeta.disablingVerification(d)[123] == 3)
        #expect(throws: (any Error).self) { try VBMeta.disablingVerification(Data(count: 4096)) }
    }
    @Test func detectsArchitecture() throws {
        var d = ext4()
        d.replaceSubrange(8192..<8196, with: Data([0x7F, 0x45, 0x4C, 0x46])); d[8192 + 18] = 0xB7
        #expect(try ImageInspector.inspect(DataReader(d), name: "s.img").architecture == .arm64)
        d[8192 + 18] = 62
        #expect(try ImageInspector.inspect(DataReader(d), name: "s.img").architecture == .x86)
    }

    static func varint(_ v: Int) -> Data { var v = v, d = Data(); repeat { let b = UInt8(v & 127); v >>= 7; d.append(v > 0 ? b | 128 : b) } while v > 0; return d }
    static func num(_ id: Int, _ v: Int) -> Data { varint(id << 3) + varint(v) }
    static func len(_ id: Int, _ b: Data) -> Data { varint(id << 3 | 2) + varint(b.count) + b }
    static func payload(minor: Int = 0, hash: Data? = nil) -> (Data, Data) {
        let body = bytes(4096), full = body + Data(count: 4096)
        let op0 = num(1, 0) + num(2, 0) + num(3, 4096) + len(6, num(1, 0) + num(2, 1))
        let op1 = num(1, 6) + len(6, num(1, 1) + num(2, 1))
        let info = num(1, 8192) + len(2, hash ?? Data(SHA256.hash(data: full)))
        let part = len(1, Data("system".utf8)) + len(7, info) + len(8, op0) + len(8, op1)
        let m = num(3, 4096) + num(12, minor) + len(13, part)
        var d = Data("CrAU".utf8)
        withUnsafeBytes(of: UInt64(2).bigEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt64(m.count).bigEndian) { d.append(contentsOf: $0) }
        d.put(UInt32(0))
        return (d + m + body, full)
    }
    @Test func payloadExtracts() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let (d, full) = Self.payload(), out = dir.appendingPathComponent("o")
        let p = try PayloadImage(DataReader(d))
        try p.extract(p.partitions[0], to: out)
        #expect(try Data(contentsOf: out) == full)
        let bad = try PayloadImage(DataReader(Self.payload(hash: Data(count: 32)).0))
        #expect(throws: (any Error).self) { try bad.extract(bad.partitions[0], to: out) }
        let inc = try PayloadImage(DataReader(Self.payload(minor: 7).0))
        #expect(inc.isIncremental)
    }
}

@Suite struct ImportTests {
    func report(_ n: String, _ c: ImageContent = .ext4, _ a: ImageArchitecture = .arm64) -> ImageReport {
        ImageReport(name: n, format: .raw, content: c, architecture: a, size: 1)
    }
    @Test func warnsAboutBareGSI() {
        let f = ROMImporter.assess([report("lineage-gsi-arm64.img")])
        #expect(f.contains { $0.text.contains("no vendor") } && f.contains { $0.text.contains("no kernel") })
    }
    @Test func onlyALoneFilesystemBecomesSystem() {
        #expect(ROMImporter.looseSystem([report("gsi.img")])?.name == "gsi.img")
        #expect(ROMImporter.looseSystem([report("example_custom.img"), report("super.img", .superPartition)]) == nil)
        #expect(ROMImporter.looseSystem([report("a.img"), report("b.img")]) == nil)
    }
    @Test func skipsUserdata() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try ext4().write(to: dir.appendingPathComponent("userdata.img"))
        #expect(try await ROMImporter.analyze([dir]).items.map(\.selected) == [false])
    }
    @Test func flagsPhoneFirmwareAndWrongArch() {
        #expect(ROMImporter.assess([report("xbl.img", .unknown), report("system.img")]).contains { $0.text.contains("physical phone") })
        #expect(ROMImporter.assess([report("system.img", .ext4, .x86)]).contains { $0.level == .blocking })
    }
    @Test func importsZip() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("s"), out = dir.appendingPathComponent("out")
        for d in [src, out] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try ext4().write(to: src.appendingPathComponent("system.img"))
        try bootV4(kernel: arm64Kernel(), ramdisk: bytes(10)).write(to: src.appendingPathComponent("boot.img"))
        let zip = dir.appendingPathComponent("rom [1].zip")
        _ = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-ck", src.path, zip.path])
        let a = try await ROMImporter.analyze([zip])
        #expect(Set(a.items.map(\.partition)) == ["system", "boot"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
        let p = try await ROMImporter.run(a.items, into: VMProfile(), imagesDir: out) { _ in }
        #expect(try Data(contentsOf: URL(fileURLWithPath: p.images.partitions["system"]!)) == ext4())
        #expect(p.images.partitions["boot"] != nil)
    }
}

@Suite struct PlannerTests {
    @Test func buildsBootFromPartitions() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        func w(_ n: String, _ d: Data) throws -> String { let u = dir.appendingPathComponent(n); try d.write(to: u); return u.path }
        let sup = try SuperImage.build([.init(name: "system_a", reader: DataReader(bytes(9000))), .init(name: "vendor_a", reader: DataReader(bytes(8192, seed: 3)))])
        let rd = Cpio.archive([("first_stage_ramdisk/fstab.cutf_cvm", bytes(10))]), gsi = ext4()
        var vb = Data("AVB0".utf8); vb.append(Data(count: 4092))
        var p = VMProfile()
        p.backend = .virtualization; p.compute.userdataGB = 4; p.boot.selinuxPermissive = true
        p.images.partitions = try [
            "super": w("super.img", sup.read(0, Int(sup.size))), "boot": w("boot.img", bootV4(kernel: arm64Kernel(), ramdisk: Data())),
            "init_boot": w("init_boot.img", bootV4(kernel: Data(), ramdisk: Cpio.archive([("init", bytes(5))]))),
            "vendor_boot": w("vendor_boot.img", vendorBootV4(ramdisk: rd, recovery: bytes(9), cmdline: "printk=1", bootconfig: "androidboot.selinux=enforcing\nandroidboot.keep=1\n")),
            "vbmeta": w("vbmeta.img", vb), "system": w("gsi.img", gsi)]
        let vm = dir.appendingPathComponent("vm")
        let b = try await BootPlanner(tools: noTools).prepare(p, in: vm) { _ in }
        #expect(b.cmdline.contains("bootconfig") && b.cmdline.contains("console=hvc0") && !b.cmdline.contains("androidboot."))
        let r = String(decoding: try Data(contentsOf: b.ramdisk!), as: UTF8.self)
        #expect(r.hasSuffix("#BOOTCONFIG\n") && r.contains("androidboot.hardware=cutf_cvm") && r.contains("androidboot.keep=1"))
        #expect(r.contains("androidboot.selinux=permissive") && !r.contains("selinux=enforcing"))
        #expect(r.contains("force_debuggable") && r.contains("ro.sf.lcd_density=420"))

        let disk = try FileReader(b.disks[0].url), parts = try GPTDisk.read(disk)
        #expect(Set(parts.map(\.name)) == ["super", "boot_a", "init_boot_a", "vendor_boot_a", "vbmeta_a", "misc", "frp"])
        let v = parts.first { $0.name == "vbmeta_a" }!
        #expect(try disk.read(v.offset + 123, 1)[0] == 3)
        let s = parts.first { $0.name == "super" }!, seg = SegmentReader()
        seg.append(disk, offset: s.offset, length: s.size)
        let merged = try SuperImage(seg)
        #expect(try merged.partitions.first { $0.name == "system_a" }!.reader.read(0, gsi.count) == gsi)
        #expect(try merged.partitions.first { $0.name == "vendor_a" }!.reader.read(0, 8192) == bytes(8192, seed: 3))
        #expect(try GPTDisk.read(FileReader(b.disks[1].url)).map(\.name) == ["metadata", "userdata"])

        // A second boot reuses the disk, including whatever the guest changed.
        try Data([7]).write(to: vm.appendingPathComponent("disks/marker"))
        let before = try FileManager.default.attributesOfItem(atPath: b.disks[0].url.path)[.systemFileNumber] as! Int
        _ = try await BootPlanner(tools: noTools).prepare(p, in: vm) { _ in }
        #expect(try FileManager.default.attributesOfItem(atPath: b.disks[0].url.path)[.systemFileNumber] as! Int == before)

        // Snapshots restore, and never touch the live disks until then.
        let d = try VMDisks(root: vm), snap = try d.takeSnapshot(named: "one")
        try Data([9]).write(to: vm.appendingPathComponent("disks/marker"))
        try d.restore(snap)
        #expect(try Data(contentsOf: vm.appendingPathComponent("disks/marker")) == Data([7]))
        #expect(d.snapshots().map(\.name) == ["one"])
        try d.wipeUserdata(includingSystem: false)
        #expect(FileManager.default.fileExists(atPath: d.system.path) && !FileManager.default.fileExists(atPath: d.userdata.path))
    }
    @Test func readsFstabsFromRamdisk() {
        let a = Cpio.archive([("init", Data("x fstab.nope".utf8)), ("first_stage_ramdisk/fstab.ranchu", Data("/dev/block/platform/a0.virtio_mmio/by-name/metadata /metadata\n".utf8))])
        let e = Cpio.entries(a + Data(count: 8) + Cpio.archive([("late", Data())]))
        #expect(e.map(\.name) == ["init", "first_stage_ramdisk/fstab.ranchu", "late"])
        #expect(BootPlanner.hardwareName(["fstab.x", "first_stage_ramdisk/fstab.ranchu"]) == "ranchu")
        #expect(BootPlanner.portableFstab(e[1].data) == Data("/dev/block/by-name/metadata /metadata\n".utf8))
        #expect(BootPlanner.portableFstab(Data("system /system".utf8)) == nil)
    }
    @Test func suppliesWhatTheLauncherWould() {
        let f = ["fstab.cf.f2fs.hctr2", "fstab.cf.ext4.hctr2", "fstab.cf.ext4.cts"]
        #expect(BootPlanner.fstabSuffix(f, hardware: "cutf_cvm") == "cf.ext4.cts")
        #expect(BootPlanner.fstabSuffix(["fstab.ranchu"], hardware: "ranchu") == nil)
        #expect(PropertyGenerator.launcherParameters(hardware: "ranchu", renderer: .software).isEmpty)
        let s = PropertyGenerator.splitArguments("a=1 androidboot.x=y=z quiet")
        #expect(s.boot == ["x": "y=z"] && s.rest == "a=1 quiet")
    }
    @Test func blocksIncompleteProfiles() {
        var p = VMProfile()
        #expect(BootPlanner.check(p, tools: noTools).contains { $0.level == .blocking })
        p.images.partitions = ["system": "/dev/null"]
        let t = BootPlanner.check(p, tools: noTools).filter { $0.level == .blocking }.map(\.text).joined()
        #expect(t.contains("kernel") && t.contains("vendor"))
    }
}

@Suite struct QEMUTests {
    let boot = PreparedBoot(mode: .directKernel, kernel: URL(fileURLWithPath: "/v/kernel"), ramdisk: URL(fileURLWithPath: "/v/ramdisk"),
                            cmdline: "console=ttyAMA0 a=b", disks: [.init(url: URL(fileURLWithPath: "/v/a,b.img"))], directory: URL(fileURLWithPath: "/v"))
    let full = QEMUCapabilities(devices: ["virtio-gpu-gl-pci", "virtio-multitouch-pci", "virtio-9p-pci", "virtio-sound-pci"], displays: ["cocoa"], venus: true)
    let sockets = QEMUCommand.Sockets(qmp: "/t/qmp", vnc: "/t/vnc", consoles: "/t/hvc")
    func value(_ a: [String], _ flag: String) -> [String] { a.indices.filter { a[$0] == flag }.map { a[$0 + 1] } }

    @Test func softwareArguments() throws {
        var p = VMProfile(); p.compute.cpuCores = 6; p.compute.memoryMB = 8192; p.peripherals.adbPort = 5601; p.name = "a,b"
        let c = try QEMUCommand.build(p, boot, caps: .init(), sockets: sockets), a = c.arguments
        #expect(value(a, "-machine") == ["virt,accel=hvf,gic-version=3"] && value(a, "-cpu") == ["host"])
        #expect(value(a, "-smp") == ["6"] && value(a, "-m") == ["8192M"] && value(a, "-name") == ["a,,b"])
        #expect(value(a, "-append") == ["console=ttyAMA0 a=b"] && value(a, "-initrd") == ["/v/ramdisk"])
        #expect(value(a, "-drive")[0].hasSuffix("file=/v/a,,b.img"))
        #expect(value(a, "-netdev") == ["user,id=net0,hostfwd=tcp:127.0.0.1:5601-:5555"])
        #expect(value(a, "-vnc") == ["unix:/t/vnc"] && !c.usesExternalWindow)
        #expect(a.contains("virtio-gpu-pci,xres=962,yres=2160") && a.contains("virtio-tablet-pci"))
    }
    @Test func acceleratedArguments() throws {
        var p = VMProfile(); p.boot.renderer = .moltenVK; p.peripherals.microphone = true; p.peripherals.sharedFolderPath = "/s"
        let c = try QEMUCommand.build(p, boot, caps: full, sockets: sockets)
        #expect(c.usesExternalWindow && c.warnings.isEmpty)
        #expect(c.arguments.contains { $0.hasPrefix("virtio-gpu-gl-pci") && $0.contains("venus=true") })
        #expect(c.arguments.contains("virtio-sound-pci,audiodev=snd0,streams=2"))
        #expect(c.arguments.contains("virtio-9p-pci,fsdev=share0,mount_tag=hostshare"))
    }
    @Test func addsConsoles() throws {
        var b = boot; b.consoles = 3; b.logcatConsole = 2; b.placeholderNICs = 2
        let c = try QEMUCommand.build(VMProfile(), b, caps: .init(), sockets: sockets)
        let nics = value(c.arguments, "-device").filter { $0.hasPrefix("virtio-net") }
        #expect(nics.count == 3 && nics[1].contains("unused1") && nics[2].contains("net0"))
        #expect(value(c.arguments, "-chardev") == ["null,id=hvc0", "null,id=hvc1", "socket,id=hvc2,server=on,wait=off,path=/t/hvc2"])
    }
    @Test func fitsScreensToTheBackend() {
        let d = DisplayConfig().fitted(to: .qemu, .software)
        #expect(d.width == 962 && d.height == 2160 && d.density == 374)
        #expect(DisplayConfig().fitted(to: .virtualization, .software) == DisplayConfig())
    }
    @Test func gpuArguments() throws {
        let engine = GPUEngine(qemu: URL(fileURLWithPath: "/q"), emulator: URL(fileURLWithPath: "/e"))
        var p = VMProfile(); p.backend = .qemu; p.boot.renderer = .gpu; p.display.width = 1082; p.display.refreshRate = 120
        // Full height, and rows that Metal can read in place.
        #expect(p.screen.width == 1080 && p.screen.height == 2424 && p.screen.density == 420)
        let c = try QEMUCommand.build(p, boot, caps: full, sockets: sockets, frames: "/md-1")
        let gpu = try #require(value(c.arguments, "-device").first { $0.hasPrefix("virtio-gpu-rutabaga-pci") })
        #expect(gpu.contains("frames=/md-1,refresh=120,xres=1080,yres=2424") && !c.usesExternalWindow && c.warnings.isEmpty)
        #expect(value(c.arguments, "-display") == ["none"] && !c.arguments.contains("-vnc"))
        #expect(engine.environment(for: p.screen)["METALDROID_GFXSTREAM"] == "/e/lib64/libgfxstream_backend.dylib")
        #expect(PropertyGenerator.bootParameters(p, slotted: true, vendorBoot: true, bootDevices: "x")["hardware.egl"] == "emulation")
        #expect(PropertyGenerator.bootParameters(p, slotted: true, vendorBoot: true, bootDevices: "x")["hardware.vulkan"] == "ranchu")
        #expect(PropertyGenerator.launcherParameters(hardware: "cutf_cvm", renderer: .gpu)["cpuvulkan.version"] == "0")
    }
    @Test func choosesTheRendererThatExists() {
        let engine = GPUEngine(qemu: URL(fileURLWithPath: "/q"), emulator: URL(fileURLWithPath: "/e"))
        var p = VMProfile(); p.backend = .qemu
        for (chosen, with, without) in [(GraphicsBackend.gpu, GraphicsBackend.gpu, GraphicsBackend.software),
                                        (.angleMetal, .gpu, .angleMetal), (.software, .software, .software)] {
            p.boot.renderer = chosen
            #expect(p.resolved(with: engine).boot.renderer == with && p.resolved(with: nil).boot.renderer == without)
        }
        p.backend = .virtualization; p.boot.renderer = .gpu
        #expect(p.resolved(with: engine) == p)
    }
    @Test func sharesFramesWithoutTearing() throws {
        let r = try FrameRing(width: 64, height: 64)
        #expect(r.acquire() == nil && r.sequence == 0)
        func frame(_ v: UInt8) -> Data { Data(repeating: v, count: 64 * 64 * 4) }
        r.publish(width: 64, height: 64, rgba: true, frame(1))
        let held = try #require(r.acquire())
        // Later frames must never land in the slot being shown.
        for v in 2..<9 {
            r.publish(width: 64, height: 64, rgba: true, frame(UInt8(v)))
            #expect((r.base + held.offset).load(as: UInt8.self) == 1)
        }
        let newest = try #require(r.acquire())
        #expect(newest.slot != held.slot && newest.sequence == 8 && (r.base + newest.offset).load(as: UInt8.self) == 8)
        #expect(Framebuffer(ring: r).frameCount == 8)
    }
    @Test func framesSensorMessages() {
        #expect([UInt8](SensorHost.message("7\n")) == [2, 0, 0, 0x80, 2, 0, 0, 0, 0x37, 10])
        #expect(SensorHost.mask == 0b1100_0111)
    }
    @Test func fallsBackLoudly() throws {
        var p = VMProfile(); p.boot.renderer = .angleMetal
        let c = try QEMUCommand.build(p, boot, caps: .init(), sockets: sockets)
        #expect(!c.usesExternalWindow && c.warnings.count == 1)
    }
    @Test func efiNeedsFirmware() throws {
        let b = PreparedBoot(mode: .efi, directory: URL(fileURLWithPath: "/v"))
        #expect(throws: (any Error).self) { try QEMUCommand.build(VMProfile(), b, caps: full, sockets: sockets) }
        let c = try QEMUCommand.build(VMProfile(), b, caps: full, sockets: sockets, firmware: (URL(fileURLWithPath: "/c"), URL(fileURLWithPath: "/w")))
        #expect(value(c.arguments, "-drive").count == 2 && !c.arguments.contains("-kernel"))
    }
    @Test func parsesCapabilities() {
        let c = QEMUCapabilities.parse(version: "QEMU emulator version 10\nx", devices: "name \"virtio-gpu-gl-pci\", bus PCI\n", displays: "none\ncocoa\n", gl: "venus=<bool>")
        #expect(c.hasGL && c.venus && c.version == "QEMU emulator version 10")
    }
    @MainActor @Test func touchEventsAreValidJSON() {
        let e = QEMUHvfBackend.inputEvents([.init(slot: 0, x: 0.5, y: 2, phase: .began)], multitouch: true)
        #expect(JSONSerialization.isValidJSONObject(e) && e.count == 4)
        #expect((e[3]["data"] as! [String: Any])["value"] as! Int == 32767)
    }
    @Test func shellQuoting() { #expect(QEMUCommand.shell("q", ["a b", "it's", "x=1"]) == "q 'a b' 'it'\\''s' x=1") }
}

@Suite struct RuntimeTests {
    @MainActor @Test func findsOnlyItsOwnLeftovers() {
        let id = UUID(), q = "/x/metaldroid-qemu -name A -uuid \(id.uuidString) -drive id=disk0,file=/lib/VMs/a/disks/system.img"
        let ps = " 10     1 \(q)\n 11   500 \(q)\n 12     1 \(q.replacingOccurrences(of: "/lib/", with: "/other/"))\n 13     1 /sbin/launchd"
        #expect(QEMUHvfBackend.leftovers(ps, id, URL(fileURLWithPath: "/lib/VMs/a")) == [10])
    }
    @MainActor @Test func findsGuestAddress() {
        let mac = "52:0a:00:ff:01:10"
        #expect(VirtualizationFrameworkBackend.address(for: mac, leases: "{\n\tip_address=192.168.64.7\n\thw_address=1,52:a:0:ff:1:10\n}\n") == "192.168.64.7")
        #expect(VirtualizationFrameworkBackend.address(for: mac, arp: "? (192.168.64.9) at 52:a:0:ff:1:10 on bridge100 ifscope [bridge]") == "192.168.64.9")
    }
    @Test func classifiesLogs() {
        #expect(LogSeverity.classify("12-29 10:00:00.000  1  2 E Tag: x", source: .logcat) == .error)
        #expect(LogSeverity.classify("12-29 10:00:00.000  1  2 I Tag: error", source: .logcat) == .normal)
        #expect(LogSeverity.classify("Kernel panic - not syncing", source: .serial) == .error)
    }
    @Test func splitsLines() {
        var out: [String] = []; let s = LineSplitter { out.append($0) }
        s.feed(Data("a\r\nb".utf8)); s.feed(Data("c\n\u{1B}[31mred\u{1B}[0m\n".utf8))
        #expect(out == ["a", "bc", "red"])
    }
    @Test func quotesADBText() { #expect(ADBClient.quoteForInput("it's a; $x") == "'it'\\''s%sa;%s$x'") }
    @Test func framebufferTracksDirtyArea() {
        let f = Framebuffer(); f.resize(4, 4); f.consumeDirty { _, _, _ in }
        f.update(.init(x: 1, y: 1, width: 1, height: 1), Data([1, 2, 3, 4]))
        f.update(.init(x: 3, y: 2, width: 1, height: 1), Data([5, 6, 7, 8]))
        f.update(.init(x: 3, y: 3, width: 5, height: 5), Data(count: 100))
        var r: Framebuffer.Rect?; f.consumeDirty { _, _, d in r = d }
        #expect(r == .init(x: 1, y: 1, width: 3, height: 2))
    }
    @Test(.timeLimit(.minutes(1))) func shortProcessesNeverHang() async throws {
        await withTaskGroup(of: Int32?.self) { g in
            for _ in 0..<200 { g.addTask { try? await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/true"), [], timeout: nil).status } }
            for await s in g { #expect(s == 0) }
        }
    }
    @Test func processTimeoutAndCapture() async throws {
        let sh = URL(fileURLWithPath: "/bin/sh")
        #expect(try await ProcessRunner.run(sh, ["-c", "echo hi; exit 3"]).status == 3)
        let t = Date()
        _ = try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sleep"), ["20"], timeout: 0.3)
        #expect(Date().timeIntervalSince(t) < 5)
    }
}
