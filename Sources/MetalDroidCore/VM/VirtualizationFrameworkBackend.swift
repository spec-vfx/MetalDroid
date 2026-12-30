import Foundation
import Virtualization

@MainActor
public final class VirtualizationFrameworkBackend: NSObject, VMBackend, VZVirtualMachineDelegate {
    public let kind = BackendKind.virtualization
    public let events: AsyncStream<VMEvent>
    public private(set) var display = DisplaySource.none

    private let emit: AsyncStream<VMEvent>.Continuation
    private var vm: VZVirtualMachine?
    private var mac = ""
    private var serial: Pipe?

    public override init() {
        (events, emit) = AsyncStream.makeStream()
        super.init()
    }

    public static func configuration(_ p: VMProfile, _ boot: PreparedBoot, serial: Pipe) throws -> VZVirtualMachineConfiguration {
        let c = VZVirtualMachineConfiguration()
        c.platform = VZGenericPlatformConfiguration()
        c.cpuCount = min(max(p.compute.cpuCores, VZVirtualMachineConfiguration.minimumAllowedCPUCount),
                         VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        c.memorySize = min(max(UInt64(p.compute.memoryMB) << 20, VZVirtualMachineConfiguration.minimumAllowedMemorySize),
                           VZVirtualMachineConfiguration.maximumAllowedMemorySize)
        switch boot.mode {
        case .directKernel:
            guard let k = boot.kernel else { throw MDError("No kernel was prepared") }
            let l = VZLinuxBootLoader(kernelURL: k)
            l.initialRamdiskURL = boot.ramdisk
            l.commandLine = boot.cmdline
            c.bootLoader = l
        case .efi:
            let l = VZEFIBootLoader(), url = boot.directory.appendingPathComponent("disks/efi-vz.bin")
            l.variableStore = FileManager.default.fileExists(atPath: url.path)
                ? VZEFIVariableStore(url: url) : try VZEFIVariableStore(creatingVariableStoreAt: url)
            c.bootLoader = l
        }
        c.storageDevices = try boot.disks.map { d in
            guard d.format == "raw" else { throw MDError("Virtualization.framework needs raw disks") }
            return VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(
                url: d.url, readOnly: false, cachingMode: .cached, synchronizationMode: .full))
        }
        let net = VZVirtioNetworkDeviceConfiguration()
        net.attachment = VZNATNetworkDeviceAttachment()
        if let m = VZMACAddress(string: p.macAddress) { net.macAddress = m }
        c.networkDevices = [net]

        let gpu = VZVirtioGraphicsDeviceConfiguration()
        gpu.scanouts = [.init(widthInPixels: p.display.width, heightInPixels: p.display.height)]
        c.graphicsDevices = [gpu]
        c.keyboards = [VZUSBKeyboardConfiguration()]
        c.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        c.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        if p.compute.dynamicMemory { c.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()] }

        let out = VZVirtioSoundDeviceOutputStreamConfiguration()
        out.sink = VZHostAudioOutputStreamSink()
        let sound = VZVirtioSoundDeviceConfiguration()
        sound.streams = [out]
        if p.peripherals.microphone {
            let mic = VZVirtioSoundDeviceInputStreamConfiguration()
            mic.source = VZHostAudioInputStreamSource()
            sound.streams.append(mic)
        }
        c.audioDevices = [sound]

        if let s = p.peripherals.sharedFolderPath {
            let fs = VZVirtioFileSystemDeviceConfiguration(tag: "hostshare")
            fs.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: URL(fileURLWithPath: s), readOnly: false))
            c.directorySharingDevices = [fs]
        }
        let port = VZVirtioConsoleDeviceSerialPortConfiguration()
        port.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: serial.fileHandleForWriting)
        c.serialPorts = [port]
        return c
    }

    public func start(_ boot: PreparedBoot, profile p: VMProfile) async throws {
        guard VZVirtualMachine.isSupported else { throw MDError("This Mac can't run virtual machines") }
        let pipe = Pipe()
        let c = try Self.configuration(p, boot, serial: pipe)
        do { try c.validate() } catch {
            let e = error as NSError
            throw MDError("Virtualization.framework rejected the configuration: \([e.localizedDescription, e.localizedFailureReason].compactMap { $0 }.joined(separator: " "))")
        }
        let emit = self.emit
        let split = LineSplitter { emit.yield(.log(.serial, $0)) }
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { split.flush(); h.readabilityHandler = nil } else { split.feed(d) }
        }
        serial = pipe
        mac = p.macAddress
        let vm = VZVirtualMachine(configuration: c)
        vm.delegate = self
        self.vm = vm
        do { try await vm.start() } catch { cleanup(); throw error }
        display = .virtualMachine(vm)
        emit.yield(.log(.host, "Virtual machine started with \(c.cpuCount) cores and \(c.memorySize >> 20) MB."))
        emit.yield(.displayChanged)
    }

    private func machine() throws -> VZVirtualMachine {
        guard let vm else { throw MDError("The virtual machine isn't running") }
        return vm
    }
    public func pause() async throws { try await machine().pause() }
    public func resume() async throws { try await machine().resume() }
    public func requestStop() async throws { try machine().requestStop() }
    public func forceStop() async {
        guard let vm else { return }
        if vm.canStop { try? await vm.stop() }
        cleanup()
        emit.yield(.ended(nil))
    }
    private func cleanup() {
        serial?.fileHandleForReading.readabilityHandler = nil
        vm = nil; serial = nil; display = .none
    }

    nonisolated public func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        Task { @MainActor in self.cleanup(); self.emit.yield(.ended(nil)) }
    }
    nonisolated public func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        let text = error.localizedDescription
        Task { @MainActor in self.cleanup(); self.emit.yield(.ended("The virtual machine stopped: \(text)")) }
    }

    /// NAT guests get their own address; there is no port forwarding to set up.
    public func adbAddress() async -> String? {
        guard vm != nil else { return nil }
        let leases = (try? String(contentsOfFile: "/var/db/dhcpd_leases", encoding: .utf8)) ?? ""
        if let ip = Self.address(for: mac, leases: leases) { return "\(ip):5555" }
        let arp = try? await ProcessRunner.run(URL(fileURLWithPath: "/usr/sbin/arp"), ["-an"], timeout: 5)
        return Self.address(for: mac, arp: arp?.text ?? "").map { "\($0):5555" }
    }

    /// Both sources drop leading zeros in each octet.
    private static func short(_ mac: String) -> String {
        mac.split(separator: ":").map { String(Int($0, radix: 16) ?? 0, radix: 16) }.joined(separator: ":")
    }
    static func address(for mac: String, leases: String) -> String? {
        leases.components(separatedBy: "}").last { $0.contains("hw_address=1,\(short(mac))\n") }?
            .firstMatch(of: #/ip_address=([0-9.]+)/#).map { String($0.1) }
    }
    static func address(for mac: String, arp: String) -> String? {
        arp.split(whereSeparator: \.isNewline).first { $0.contains(" at \(short(mac)) ") }?
            .firstMatch(of: #/\(([0-9.]+)\)/#).map { String($0.1) }
    }

    // VZVirtualMachineView handles pointer, scroll and keyboard input itself.
    public func send(key: GuestKey) -> Bool { false }
    public func send(touches: [TouchPoint]) {}
    public func send(qcode: String, down: Bool) {}
}
