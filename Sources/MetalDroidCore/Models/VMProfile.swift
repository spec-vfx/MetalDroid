import Foundation

public enum BackendKind: String, Codable, CaseIterable, Sendable {
    case virtualization, qemu
    public var title: String { self == .virtualization ? "Virtualization.framework" : "QEMU + HVF" }
}

public enum GraphicsBackend: String, Codable, CaseIterable, Sendable {
    case gpu, angleMetal, moltenVK, software
    public var title: String {
        switch self {
        case .gpu: "Mac GPU"
        case .angleMetal: "Metal via ANGLE"
        case .moltenVK: "MoltenVK"
        case .software: "Software"
        }
    }
}

public enum ScalingMode: String, Codable, CaseIterable, Sendable {
    case pixelPerfect, sharpBilinear, nativeHiDPI
    public var title: String {
        switch self {
        case .pixelPerfect: "Pixel-Perfect"
        case .sharpBilinear: "Sharp Bilinear"
        case .nativeHiDPI: "Native HiDPI"
        }
    }
}

public enum NetworkMode: String, Codable, CaseIterable, Sendable {
    case nat, bridged
    public var title: String { self == .nat ? "NAT" : "Bridged" }
}

public enum BootMode: String, Codable, CaseIterable, Sendable {
    /// Load the kernel and ramdisk ourselves (Android partition images).
    case directKernel
    /// Boot a complete disk image through UEFI (e.g. LineageOS virtio builds).
    case efi
    public var title: String { self == .directKernel ? "Direct kernel" : "UEFI disk" }
}

public enum RootHook: String, Codable, CaseIterable, Sendable {
    case none, magisk, kernelSU
    public var title: String {
        switch self {
        case .none: "None"
        case .magisk: "Magisk"
        case .kernelSU: "KernelSU"
        }
    }
}

public struct ComputeConfig: Codable, Hashable, Sendable {
    public var cpuCores = 4
    public var memoryMB = 4096
    public var dynamicMemory = false
    public var userdataGB = 32
}

public struct DisplayConfig: Codable, Hashable, Sendable {
    public var width = 1080
    public var height = 2424
    public var density = 420
    public var refreshRate = 60
    public var scaling = ScalingMode.nativeHiDPI
    public var showStats = false

    /// QEMU's VNC server cuts off everything below row 2160, so taller screens are scaled down to fit.
    /// Density shrinks with them, which keeps the layout the same.
    func fitted(to backend: BackendKind, _ renderer: GraphicsBackend) -> DisplayConfig {
        var d = self
        // Metal needs 16-byte rows to draw straight from shared memory.
        if backend == .qemu, renderer == .gpu { d.width = width / 4 * 4; return d }
        guard backend == .qemu, height > 2160 else { return self }
        let scale = 2160 / Double(height)
        d.height = 2160
        d.width = Int((Double(width) * scale / 2).rounded()) * 2
        d.density = Int((Double(density) * scale).rounded())
        return d
    }
}

public struct BootConfig: Codable, Hashable, Sendable {
    public var mode = BootMode.directKernel
    public var renderer = GraphicsBackend.software
    public var kernelPath: String?
    public var ramdiskPath: String?
    public var dtbPath: String?
    public var extraCmdline = ""
    public var bypassAVB = true
    public var selinuxPermissive = false
    public var rootHook = RootHook.none
    /// boot/init_boot image already patched by Magisk or KernelSU.
    public var patchedBootImagePath: String?
    /// Every kernel and Android message. Printing them goes through an emulated serial port, which slows the VM down.
    public var detailedLog = false
}

public struct PeripheralConfig: Codable, Hashable, Sendable {
    public var sharedFolderPath: String?
    public var clipboardPaste = true
    public var webcam = false
    public var microphone = false
    public var network = NetworkMode.nat
    public var bridgeInterface = "en0"
    public var adbEnabled = true
    public var adbPort = 5555
}

/// Where the VM's storage comes from. Sources are never written to.
public struct ImageConfig: Codable, Hashable, Sendable {
    /// Complete disk that already has its own partition table.
    public var diskPath: String?
    /// Partition name (without slot suffix) -> image path.
    public var partitions: [String: String] = [:]
    public var isEmpty: Bool { diskPath == nil && partitions.isEmpty }
}

public struct VMProfile: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID()
    public var name = "Android"
    public var presetID = "custom"
    public var backend = BackendKind.virtualization
    public var compute = ComputeConfig()
    public var display = DisplayConfig()
    public var boot = BootConfig()
    public var peripherals = PeripheralConfig()
    public var images = ImageConfig()
    /// Property overrides such as ro.product.model.
    public var properties: [String: String] = [:]
    public var macAddress = VMProfile.randomMAC()
    public var createdAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))

    public init() {}

    /// The screen the guest will really get.
    var screen: DisplayConfig { display.fitted(to: backend, boot.renderer) }

    /// Any GPU choice uses MetalDroid's own engine when it is there. Without it, "Mac GPU" falls back to software.
    func resolved(with engine: GPUEngine?) -> VMProfile {
        var p = self
        if backend == .qemu, boot.renderer != .software {
            if engine != nil { p.boot.renderer = .gpu } else if boot.renderer == .gpu { p.boot.renderer = .software }
        }
        return p
    }

    public static func randomMAC() -> String {
        let tail = (0..<5).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }
        return (["52"] + tail).joined(separator: ":")
    }
}

public struct ResolutionPreset: Identifiable, Hashable, Sendable {
    public let name: String, width: Int, height: Int, density: Int
    public var id: String { name }
    public static let all: [ResolutionPreset] = [
        .init(name: "Pixel 9 / 10", width: 1080, height: 2424, density: 420),
        .init(name: "Pixel 9 / 10 Pro", width: 1280, height: 2856, density: 480),
        .init(name: "OPPO Find X8", width: 1256, height: 2760, density: 480),
        .init(name: "Xiaomi 15", width: 1200, height: 2670, density: 480),
        // Listings disagree on this panel; 1120x2436 is the most repeated figure.
        .init(name: "Xiaomi 18", width: 1120, height: 2436, density: 420),
    ]
}
