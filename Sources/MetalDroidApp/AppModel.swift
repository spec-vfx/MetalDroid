import AppKit
import MetalDroidCore
import SwiftUI

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    private(set) var profiles: [VMProfile] = []
    private(set) var diskUsage: [UUID: Int64] = [:]
    private(set) var snapshots: [UUID: [Snapshot]] = [:]
    private(set) var toolPaths: [Tool: URL] = [:]
    var settings = AppSettings() { didSet { if settings != oldValue { settingsChanged() } } }
    /// The VM whose settings are open.
    var selection: UUID?
    var alert: String?
    /// VMs being set up, and what went wrong with the last try.
    private(set) var installs: [UUID: InstallProgress] = [:]
    private(set) var installErrors: [UUID: String] = [:]
    /// Waiting for the user to agree to a download.
    var pendingInstall: PendingInstall?
    /// The VM whose window is in front, for the Device menu.
    var frontDevice: UUID?
    @ObservationIgnored var openLibrary: () -> Void = {}
    @ObservationIgnored private var installTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var store: ProfileStore?
    private var sessions: [UUID: VMSession] = [:]

    var tools: ToolLocator { ToolLocator(overrides: settings.toolPaths) }
    var missingTools: [Tool] { Tool.allCases.filter { $0.isRequired && toolPaths[$0] == nil } }
    /// Google's tools, while MetalDroid's engine has no use without them.
    var androidToolsBytes: Int64 {
        guard let store, ToolLocator.bundled(.qemu) != nil else { return 0 }
        _ = toolPaths // Checked again whenever the tools are.
        return AndroidTools(store: store).bytesNeeded(tools)
    }
    private(set) var toolsProgress: InstallProgress?
    private(set) var toolsError: String?
    @ObservationIgnored private var toolsTask: Task<Void, Never>?
    func installAndroidTools() {
        guard let store, toolsProgress == nil else { return }
        toolsProgress = .init("Getting ready"); toolsError = nil
        let t = tools
        toolsTask = Task {
            do {
                try await AndroidTools(store: store).install(t) { s in Task { @MainActor in if self.toolsProgress != nil { self.toolsProgress = s } } }
            } catch { if !(error is CancellationError) { toolsError = error.localizedDescription } }
            toolsProgress = nil; refreshTools()
        }
    }
    func cancelAndroidTools() { toolsTask?.cancel() }
    var imagesDirectory: URL? { store?.imagesDir }
    var dataDirectory: URL? { store?.root }

    private init() {
        do {
            let s = try ProfileStore()
            store = s
            settings = s.loadSettings()
            let r = s.loadAll()
            profiles = r.profiles
            if !r.errors.isEmpty { alert = "Some VM profiles couldn't be read and were left untouched:\n" + r.errors.joined(separator: "\n") }
        } catch { alert = "MetalDroid can't use its data folder: \(error.localizedDescription)" }
        refreshTools(); profiles.forEach { refreshStorage($0.id) }
        ready = true
    }

    private func settingsChanged() {
        // Loading them also lands here, before AppModel.shared exists for anyone else to use.
        guard ready else { return }
        DeviceWindows.shared.applyAppearance()
        attempt { try store?.save(settings) }
        refreshTools()
        sessions.values.forEach { $0.lineLimit = settings.consoleLineLimit }
    }
    func refreshTools() {
        let t = tools
        toolPaths = Dictionary(uniqueKeysWithValues: Tool.allCases.compactMap { tool in t.locate(tool).map { (tool, $0) } })
    }
    private func attempt(_ f: () throws -> Void) { do { try f() } catch { alert = error.localizedDescription } }

    // MARK: Profiles

    func profile(_ id: UUID?) -> VMProfile? { profiles.first { $0.id == id } }

    func save(_ p: VMProfile) {
        attempt { try store?.save(p) }
        if let i = profiles.firstIndex(where: { $0.id == p.id }) { profiles[i] = p } else { profiles.append(p) }
    }
    @discardableResult
    func create(_ preset: OEMPreset) -> UUID {
        var p = preset.makeProfile()
        let names = Set(profiles.map(\.name))
        var n = 2
        while names.contains(p.name) { p.name = "\(preset.name) \(n)"; n += 1 }
        // Give each VM its own adb port so they can run side by side.
        let ports = Set(profiles.map(\.peripherals.adbPort))
        while ports.contains(p.peripherals.adbPort) { p.peripherals.adbPort += 2 }
        save(p)
        return p.id
    }
    func trash(_ id: UUID) {
        guard !session(id).isActive, installs[id] == nil else { return }
        attempt {
            try store?.trash(id)
            profiles.removeAll { $0.id == id }; sessions[id] = nil; installErrors[id] = nil
            if selection == id { selection = nil }
            DeviceWindows.shared.close(id)
        }
    }

    func session(_ id: UUID) -> VMSession {
        if let s = sessions[id] { return s }
        let s = VMSession(profile: profile(id) ?? VMProfile(), directory: store?.vmDirectory(id))
        s.lineLimit = settings.consoleLineLimit
        sessions[id] = s
        return s
    }
    var activeSessions: [VMSession] { sessions.values.filter(\.isActive) }

    func boot(_ id: UUID) {
        guard let p = profile(id), let dir = store?.vmDirectory(id) else { return }
        refreshTools()
        session(id).start(p, directory: dir, tools: tools)
    }

    /// Boots if needed, and shows the device.
    func launch(_ id: UUID) {
        if !session(id).isActive { boot(id) }
        DeviceWindows.shared.show(id)
    }

    // MARK: One-click systems

    struct PendingInstall: Identifiable { let id = UUID(); let recipe: SystemRecipe, vm: UUID?, bytes: Int64 }

    /// Sets a system up and starts it. Asks first if that needs a download.
    func spinUp(_ r: SystemRecipe, into vm: UUID? = nil) {
        guard androidToolsBytes == 0 else { alert = "First, get Google's Android tools with the button at the top."; return }
        // An empty VM of the same kind is one that was never finished.
        let vm = vm ?? profiles.first { $0.presetID == r.id && $0.images.isEmpty && installs[$0.id] == nil }?.id
        let bytes = SystemInstaller.bytesToDownload(r, having: profiles)
        if bytes > 0 { pendingInstall = .init(recipe: r, vm: vm, bytes: bytes) } else { install(r, vm) }
    }
    func install(_ r: SystemRecipe, _ vm: UUID?) {
        guard let store, let preset = OEMPreset.named(r.id) else { return }
        let id = vm ?? create(preset)
        guard let p = profile(id), installs[id] == nil else { return }
        installs[id] = .init("Getting ready"); installErrors[id] = nil
        let others = profiles, installer = SystemInstaller(store: store)
        installTasks[id] = Task {
            do {
                let done = try await installer.install(r, into: p, having: others) { s in
                    Task { @MainActor in if self.installs[id] != nil { self.installs[id] = s } }
                }
                installs[id] = nil
                // Settings may have been changed meanwhile, so only take what was installed.
                guard var now = profile(id) else { return }
                now.images = done.images; save(now); launch(id)
            } catch {
                installs[id] = nil
                if !(error is CancellationError) { installErrors[id] = error.localizedDescription }
            }
            installTasks[id] = nil
        }
    }
    func clearInstallError(_ id: UUID) { installErrors[id] = nil }
    func cancelInstall(_ id: UUID) { installTasks[id]?.cancel() }

    // MARK: Storage

    private func disks(_ id: UUID) throws -> VMDisks {
        guard let store else { throw MDError("MetalDroid's data folder isn't available") }
        return try VMDisks(root: store.vmDirectory(id))
    }
    func refreshStorage(_ id: UUID) {
        guard let d = try? disks(id) else { return }
        diskUsage[id] = d.bytesUsed; snapshots[id] = d.snapshots()
    }
    /// Disk files may only be cloned, replaced or removed while nothing has them open.
    private func changeDisks(_ id: UUID, _ f: (VMDisks) throws -> Void) {
        guard !session(id).isActive else { alert = "Stop this VM first."; return }
        attempt { try f(disks(id)) }
        refreshStorage(id)
    }
    func takeSnapshot(_ id: UUID) {
        changeDisks(id) { try $0.takeSnapshot(named: Date().formatted(date: .abbreviated, time: .shortened)) }
    }
    func restore(_ s: Snapshot, _ id: UUID) { changeDisks(id) { try $0.restore(s) } }
    func delete(_ s: Snapshot, _ id: UUID) { changeDisks(id) { try $0.delete(s) } }
    func wipe(_ id: UUID) {
        let whole = profile(id)?.boot.mode == .efi
        changeDisks(id) { try $0.wipeUserdata(includingSystem: whole) }
    }

    func openShell(_ id: UUID) {
        guard let cmd = session(id).shellCommand, let dir = store?.vmDirectory(id) else {
            alert = "ADB isn't connected yet. It connects once Android has booted."; return
        }
        attempt {
            let f = dir.appendingPathComponent("adb-shell.command")
            try "#!/bin/sh\nexec \(cmd)\n".write(to: f, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.path)
            NSWorkspace.shared.open(f)
        }
    }
}
