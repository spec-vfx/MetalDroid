import Foundation

/// What the installed QEMU actually supports. Builds differ, and Homebrew's omits OpenGL.
public struct QEMUCapabilities: Equatable, Sendable {
    public var version = ""
    public var devices: Set<String> = []
    public var displays: Set<String> = []
    public var venus = false
    public init(version: String = "", devices: Set<String> = [], displays: Set<String> = [], venus: Bool = false) {
        self.version = version; self.devices = devices; self.displays = displays; self.venus = venus
    }
    public var hasGL: Bool { devices.contains("virtio-gpu-gl-pci") && displays.contains("cocoa") }

    public static func probe(_ qemu: URL) async throws -> QEMUCapabilities {
        async let v = ProcessRunner.run(qemu, ["--version"])
        async let d = ProcessRunner.run(qemu, ["-device", "help"])
        async let s = ProcessRunner.run(qemu, ["-display", "help"])
        async let g = ProcessRunner.run(qemu, ["-device", "virtio-gpu-gl-pci,help"])
        let (ver, dev, dis, gl) = try await (v, d, s, g)
        guard ver.status == 0 else { throw MDError("QEMU didn't start: \(ver.errorText)") }
        return parse(version: ver.text, devices: dev.text + dev.errorText, displays: dis.text, gl: gl.text)
    }

    static func parse(version: String, devices: String, displays: String, gl: String) -> QEMUCapabilities {
        let names = devices.matches(of: #/name "([^"]+)"/#).map { String($0.1) }
        return .init(version: version.split(whereSeparator: \.isNewline).first.map(String.init) ?? "",
                     devices: Set(names), displays: Set(displays.split(whereSeparator: \.isWhitespace).map(String.init)),
                     venus: gl.contains("venus="))
    }
}

public struct QEMUCommand: Equatable, Sendable {
    public struct Sockets: Equatable, Sendable {
        public let qmp: String, vnc: String, consoles: String
        public init(qmp: String, vnc: String, consoles: String) { self.qmp = qmp; self.vnc = vnc; self.consoles = consoles }
        func console(_ i: Int) -> String { consoles + "\(i)" }
    }
    public var arguments: [String]
    public var usesExternalWindow: Bool
    public var warnings: [String]

    /// Commas separate options in QEMU arguments, so literal ones are doubled.
    static func esc(_ s: String) -> String { s.replacingOccurrences(of: ",", with: ",,") }

    public static func build(_ p: VMProfile, _ boot: PreparedBoot, caps: QEMUCapabilities, sockets: Sockets,
                             firmware: (code: URL, vars: URL)? = nil, frames: String? = nil) throws -> QEMUCommand {
        var warnings: [String] = []
        let gl = frames == nil && p.boot.renderer != .software && caps.hasGL
        if frames == nil && p.boot.renderer != .software && !caps.hasGL {
            warnings.append("This QEMU build has no virtio-gpu-gl. Using the software display instead of \(p.boot.renderer.title).")
        }
        var a = ["-name", esc(p.name), "-uuid", p.id.uuidString, "-nodefaults",
                 "-machine", "virt,accel=hvf,gic-version=3", "-cpu", "host",
                 "-smp", "\(p.compute.cpuCores)", "-m", "\(p.compute.memoryMB)M"]
        switch boot.mode {
        case .directKernel:
            guard let k = boot.kernel else { throw MDError("No kernel was prepared") }
            a += ["-kernel", k.path]
            if let r = boot.ramdisk { a += ["-initrd", r.path] }
            if let d = boot.dtb { a += ["-dtb", d.path] }
            a += ["-append", boot.cmdline]
        case .efi:
            guard let f = firmware else { throw MDError("QEMU's UEFI firmware was not found") }
            a += ["-drive", "if=pflash,unit=0,format=raw,readonly=on,file=\(esc(f.code.path))",
                  "-drive", "if=pflash,unit=1,format=raw,file=\(esc(f.vars.path))"]
        }
        for (i, d) in boot.disks.enumerated() {
            a += ["-drive", "if=none,id=disk\(i),format=\(d.format),cache=writeback,discard=unmap,file=\(esc(d.url.path))",
                  "-device", "virtio-blk-pci,drive=disk\(i)" + (boot.mode == .efi ? ",bootindex=\(i)" : "")]
        }
        let per = p.peripherals
        switch per.network {
        case .nat:
            a += ["-netdev", "user,id=net0" + (per.adbEnabled ? ",hostfwd=tcp:127.0.0.1:\(per.adbPort)-:5555" : "")]
        case .bridged:
            a += ["-netdev", "vmnet-bridged,id=net0,ifname=\(esc(per.bridgeInterface))"]
        }
        for i in 0..<boot.placeholderNICs { a += ["-netdev", "hubport,id=unused\(i),hubid=\(i)", "-device", "virtio-net-pci,romfile=,netdev=unused\(i)"] }
        a += ["-device", "virtio-net-pci,romfile=,netdev=net0,mac=\(p.macAddress)"]

        let screen = p.display.fitted(to: .qemu, p.boot.renderer), size = "xres=\(screen.width),yres=\(screen.height)"
        if let frames {
            a += ["-device", "virtio-gpu-rutabaga-pci,x-gfxstream-gles=on,gfxstream-vulkan=on,x-gfxstream-composer=on,hostmem=4G,"
                    + "frames=\(frames),refresh=\(screen.refreshRate),\(size)", "-display", "none"]
        } else if gl {
            var dev = "virtio-gpu-gl-pci,\(size)"
            if p.boot.renderer == .moltenVK {
                if caps.venus { dev += ",blob=true,venus=true,hostmem=4G" }
                else { warnings.append("This QEMU build has no Venus Vulkan support. Using OpenGL through ANGLE.") }
            }
            a += ["-device", dev, "-display", "cocoa,gl=es"]
        } else {
            a += ["-device", "virtio-gpu-pci,\(size)", "-display", "none", "-vnc", "unix:\(esc(sockets.vnc))"]
        }
        a += ["-device", "virtio-keyboard-pci"]
        a += ["-device", caps.devices.contains("virtio-multitouch-pci") ? "virtio-multitouch-pci" : "virtio-tablet-pci"]
        a += ["-device", "virtio-rng-pci"]
        if p.compute.dynamicMemory { a += ["-device", "virtio-balloon-pci,free-page-reporting=on"] }
        if caps.devices.contains("virtio-sound-pci") {
            // One stream is playback only; the second is capture.
            a += ["-audiodev", "coreaudio,id=snd0", "-device", "virtio-sound-pci,audiodev=snd0,streams=\(per.microphone ? 2 : 1)"]
        } else if per.microphone {
            warnings.append("This QEMU build has no virtio sound device, so the microphone is off.")
        }
        if let s = per.sharedFolderPath {
            if caps.devices.contains("virtio-9p-pci") {
                a += ["-fsdev", "local,id=share0,security_model=mapped-xattr,path=\(esc(s))",
                      "-device", "virtio-9p-pci,fsdev=share0,mount_tag=hostshare"]
            } else { warnings.append("This QEMU build has no 9p support, so the shared folder is off.") }
        }
        if boot.consoles > 0 {
            a += ["-device", "virtio-serial-pci,id=consoles,max_ports=31"]
            for i in 0..<boot.consoles {
                a += ["-chardev", boot.connectedConsoles.contains(i) ? "socket,id=hvc\(i),server=on,wait=off,path=\(esc(sockets.console(i)))" : "null,id=hvc\(i)",
                      "-device", "virtconsole,bus=consoles.0,chardev=hvc\(i)"]
            }
        }
        a += ["-qmp", "unix:\(esc(sockets.qmp)),server=on,wait=off", "-serial", "stdio", "-monitor", "none"]
        return QEMUCommand(arguments: a, usesExternalWindow: gl, warnings: warnings)
    }

    /// Copy-pasteable form for the console.
    public static func shell(_ exe: String, _ args: [String]) -> String {
        ([exe] + args).map { s in
            s.range(of: "^[A-Za-z0-9_@%+=:,./-]+$", options: .regularExpression) != nil
                ? s : "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }
}
