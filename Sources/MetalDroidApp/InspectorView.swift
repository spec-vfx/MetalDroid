import MetalDroidCore
import SwiftUI
import UniformTypeIdentifiers

struct InspectorView: View {
    @Environment(AppModel.self) private var model
    let id: UUID
    let importImages: () -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var advanced = false
    @ViewState private var restoring: Snapshot?
    @ViewState private var newKey = ""
    @ViewState private var newValue = ""

    private var p: VMProfile { model.profile(id) ?? VMProfile() }
    private func bind<T>(_ k: WritableKeyPath<VMProfile, T>) -> Binding<T> {
        Binding { p[keyPath: k] } set: { var q = p; q[keyPath: k] = $0; model.save(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
        Form {
            Section {
                TextField("Name", text: bind(\.name))
                Picker("Device", selection: resolution) {
                    ForEach(ResolutionPreset.all) { Text($0.name).tag($0.name) }
                    Text("Custom").tag("Custom")
                }
                Picker("Refresh rate", selection: bind(\.display.refreshRate)) { Text("60 Hz").tag(60); Text("120 Hz").tag(120) }
                slider("CPU cores", value: bind(\.compute.cpuCores), 2...HostLimits.maxCores, step: 1) { "\($0)" }
                slider("Memory", value: bind(\.compute.memoryMB), 2048...HostLimits.maxMemoryMB, step: 1024) { "\($0 / 1024) GB" }
            } footer: {
                if model.session(id).isActive { Text("Changes take effect the next time it starts.").foregroundStyle(Color.muted) }
            }
            checks
            snapshots
            Section { Toggle("Advanced", isOn: $advanced.animation(.glide)) }
            if advanced {
            images
            Section("Hardware") {
                Toggle("Dynamic memory", isOn: bind(\.compute.dynamicMemory)).help("Adds a balloon device, so the guest can return unused memory")
                Stepper("Userdata size: \(p.compute.userdataGB) GB", value: bind(\.compute.userdataGB), in: 8...512, step: 8)
                    .help("Applies when userdata is created or wiped. Space is only used as Android fills it.")
                TextField("Width", value: clamped(\.display.width, 320...4096), format: .number.grouping(.never))
                TextField("Height", value: clamped(\.display.height, 320...4096), format: .number.grouping(.never))
                slider("Density", value: bind(\.display.density), 120...640, step: 20) { "\($0) dpi" }
                Picker("Scaling", selection: bind(\.display.scaling)) { ForEach(ScalingMode.allCases, id: \.self) { Text($0.title).tag($0) } }
                    .disabled(p.backend == .virtualization)
                    .help(p.backend == .virtualization ? "Virtualization.framework scales its own display" : "How guest pixels map to your screen")
                Toggle("Frame rate overlay", isOn: bind(\.display.showStats))
            }
            Section("Boot") {
                Picker("Backend", selection: bind(\.backend)) { ForEach(BackendKind.allCases, id: \.self) { Text($0.title).tag($0) } }
                Picker("Boot mode", selection: bind(\.boot.mode)) { ForEach(BootMode.allCases, id: \.self) { Text($0.title).tag($0) } }
                Picker("Renderer", selection: bind(\.boot.renderer)) { ForEach(GraphicsBackend.allCases, id: \.self) { Text($0.title).tag($0) } }
                if p.boot.mode == .directKernel {
                    PathRow(title: "Kernel", empty: "From boot image", path: bind(\.boot.kernelPath))
                    PathRow(title: "Ramdisk", empty: "From boot images", path: bind(\.boot.ramdiskPath))
                    if p.backend == .qemu { PathRow(title: "Device tree", empty: "QEMU default", path: bind(\.boot.dtbPath)) }
                    TextField("Extra kernel arguments", text: bind(\.boot.extraCmdline), axis: .vertical)
                        .font(.system(size: 12, design: .monospaced)).lineLimit(1...4)
                    Toggle("Detailed boot logs", isOn: bind(\.boot.detailedLog)).help("Slows the VM down")
                    Toggle("Bypass AVB and dm-verity", isOn: bind(\.boot.bypassAVB)).help("Needed for modified images and for property overrides")
                    Toggle("Permissive SELinux", isOn: bind(\.boot.selinuxPermissive)).help("Only userdebug and eng builds honor this. User builds ignore it.")
                    Picker("Root", selection: bind(\.boot.rootHook)) { ForEach(RootHook.allCases, id: \.self) { Text($0.title).tag($0) } }
                    if p.boot.rootHook != .none {
                        PathRow(title: "Patched image", empty: "Choose a boot or init_boot image", path: bind(\.boot.patchedBootImagePath))
                    }
                }
            }
            if p.boot.mode == .directKernel { properties }
            Section("Peripherals") {
                PathRow(title: "Shared folder", empty: "None", path: bind(\.peripherals.sharedFolderPath), folder: true)
                if p.peripherals.sharedFolderPath != nil {
                    Text("Mount it as root in the guest: \(mountCommand)").font(.ui(11)).foregroundStyle(Color.muted).textSelection(.enabled)
                }
                Toggle("Paste Mac clipboard with ⌘V", isOn: bind(\.peripherals.clipboardPaste)).help("Types the text into Android through ADB. Android blocks reading its clipboard from outside.")
                Toggle("Microphone", isOn: bind(\.peripherals.microphone))
                Toggle("Webcam", isOn: bind(\.peripherals.webcam)).disabled(!p.peripherals.webcam).help("Neither backend can pass a webcam to the guest")
                Picker("Network", selection: bind(\.peripherals.network)) { ForEach(NetworkMode.allCases, id: \.self) { Text($0.title).tag($0) } }
                if p.peripherals.network == .bridged { TextField("Interface", text: bind(\.peripherals.bridgeInterface)) }
                Toggle("ADB", isOn: bind(\.peripherals.adbEnabled))
                if p.peripherals.adbEnabled {
                    if p.backend == .qemu { TextField("Port on 127.0.0.1", value: clamped(\.peripherals.adbPort, 1024...65535), format: .number.grouping(.never)) }
                    else { Text("MetalDroid finds the VM's own address and connects to port 5555.").font(.ui(11)).foregroundStyle(Color.muted) }
                }
            }
            if let preset = OEMPreset.named(p.presetID), !preset.notes.isEmpty {
                Section("About \(preset.name)") {
                    ForEach(preset.notes, id: \.self) { Text($0).font(.ui(12)).foregroundStyle(Color.muted) }
                    if !preset.expectedPartitions.isEmpty {
                        Text("System-side partitions: \(preset.expectedPartitions.joined(separator: ", "))").font(.ui(12)).foregroundStyle(Color.muted).textSelection(.enabled)
                    }
                }
            }
            }
        }
        .formStyle(.grouped).scrollContentBackground(.hidden).background(Color.paper).font(.ui(13))
            Hairline()
            HStack { Spacer(); Button("Done") { dismiss() }.buttonStyle(PillButton(primary: true)).keyboardShortcut(.defaultAction) }.padding(14)
        }
        .frame(width: 460, height: 560).background(Color.paper)
        // Otherwise the name field takes focus and stray typing renames a VM.
        .onAppear { DispatchQueue.main.async { NSApp.keyWindow?.makeFirstResponder(nil) } }
        .confirmationDialog("Restore this snapshot?", isPresented: .init(get: { restoring != nil }, set: { if !$0 { restoring = nil } }), presenting: restoring) { s in
            Button("Restore", role: .destructive) { model.restore(s, id) }
        } message: { Text("The VM's current disks are replaced by “\($0.name)”. Take a snapshot first if you want to keep them.") }
    }

    private var mountCommand: String {
        p.backend == .qemu ? "mount -t 9p -o trans=virtio hostshare /mnt/hostshare" : "mount -t virtiofs hostshare /mnt/hostshare"
    }

    @ViewBuilder private var checks: some View {
        let f = BootPlanner.check(p, tools: model.tools)
        if !f.isEmpty { Section("Before you boot") { ForEach(f) { FindingRow(finding: $0) } } }
    }

    private var images: some View {
        Section("Images") {
            if let d = p.images.diskPath {
                imageRow("Complete disk", d) { var q = p; q.images.diskPath = nil; model.save(q) }
            }
            ForEach(p.images.partitions.sorted { $0.key < $1.key }, id: \.key) { name, path in
                imageRow(name, path) { var q = p; q.images.partitions[name] = nil; model.save(q) }
            }
            Button("Import Images…", action: importImages).buttonStyle(FlatButton())
        }
    }
    private func imageRow(_ name: String, _ path: String, remove: @escaping () -> Void) -> some View {
        HStack {
            Text(name); Spacer()
            IconButton(title: "Show \(name) in Finder", symbol: "magnifyingglass") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
            IconButton(title: "Detach \(name)", symbol: "minus.circle", action: remove)
        }.help(path)
    }

    private var properties: some View {
        Section("Property overrides") {
            ForEach(p.properties.sorted { $0.key < $1.key }, id: \.key) { k, v in
                HStack {
                    Text("\(k)=\(v)").font(.system(size: 11, design: .monospaced)).textSelection(.enabled); Spacer()
                    IconButton(title: "Remove \(k)", symbol: "minus.circle") { var q = p; q.properties[k] = nil; model.save(q) }
                }
            }
            TextField("Property", text: $newKey, prompt: Text("ro.product.model"))
            TextField("Value", text: $newValue)
            Button("Add Property") {
                var q = p; q.properties[newKey.trimmingCharacters(in: .whitespaces)] = newValue; model.save(q)
                newKey = ""; newValue = ""
            }
            .buttonStyle(FlatButton()).disabled(newKey.range(of: "^\\s*[A-Za-z0-9_.@:-]+\\s*$", options: .regularExpression) == nil)
        }
    }

    private var snapshots: some View {
        let list = model.snapshots[id] ?? [], active = model.session(id).isActive
        return Section("Snapshots") {
            if list.isEmpty { Text("A snapshot saves this VM's disks so you can return to them.").foregroundStyle(Color.muted) }
            ForEach(list) { s in
                HStack {
                    Text(s.name); Spacer()
                    Button("Restore") { restoring = s }.buttonStyle(FlatButton())
                    IconButton(title: "Delete snapshot \(s.name)", symbol: "trash") { model.delete(s, id) }
                }.disabled(active)
            }
            Button("Take Snapshot") { model.takeSnapshot(id) }.buttonStyle(FlatButton()).disabled(active)
                .help(active ? "Stop the VM first, so the disks are consistent" : "")
        }
    }

    private var resolution: Binding<String> {
        Binding { ResolutionPreset.all.first { $0.width == p.display.width && $0.height == p.display.height }?.name ?? "Custom" } set: { n in
            guard let r = ResolutionPreset.all.first(where: { $0.name == n }) else { return }
            var q = p; q.display.width = r.width; q.display.height = r.height; q.display.density = r.density; model.save(q)
        }
    }
    private func clamped(_ k: WritableKeyPath<VMProfile, Int>, _ r: ClosedRange<Int>) -> Binding<Int> {
        let b = bind(k)
        return Binding { b.wrappedValue } set: { b.wrappedValue = min(r.upperBound, max(r.lowerBound, $0)) }
    }
    private func slider(_ title: String, value: Binding<Int>, _ r: ClosedRange<Int>, step: Int, label: @escaping (Int) -> String) -> some View {
        VStack(spacing: 2) {
            HStack { Text(title); Spacer(); Text(label(value.wrappedValue)).foregroundStyle(Color.muted).monospacedDigit() }
            Slider(value: Binding { Double(value.wrappedValue) } set: {
                let v = Int(($0 / Double(step)).rounded()) * step
                if v != value.wrappedValue { value.wrappedValue = v }
            }, in: Double(r.lowerBound)...Double(max(r.upperBound, r.lowerBound + step))).controlSize(.small).labelsHidden()
                .accessibilityLabel(title).accessibilityValue(label(value.wrappedValue))
        }
    }
}

struct PathRow: View {
    let title: String, empty: String
    @Binding var path: String?
    var folder = false
    @ViewState private var choosing = false
    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Text(path.map { ($0 as NSString).lastPathComponent } ?? empty).foregroundStyle(Color.muted).lineLimit(1).truncationMode(.middle).help(path ?? empty)
            if path != nil { IconButton(title: "Clear \(title)", symbol: "xmark") { path = nil } }
            IconButton(title: "Choose \(title)", symbol: "folder") { choosing = true }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: folder ? [.folder] : [.data, .item]) { if case .success(let u) = $0 { path = u.path } }
    }
}
