import MetalDroidCore
import SwiftUI

struct ImportRequest: Identifiable {
    let id = UUID()
    var urls: [URL]
    var target: UUID?
}

/// Inspects first, copies only after the user confirms.
struct ImportView: View {
    enum Target: Hashable { case new(String), existing(UUID) }
    let request: ImportRequest
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState private var analysis: ImportAnalysis?
    @ViewState private var target = Target.new("custom")
    @ViewState private var busy: String?
    @ViewState private var error: String?
    @ViewState private var work: Task<Void, Never>?
    @ViewState private var choosing = false
    @ViewState private var dropping = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Import a ROM").font(.ui(18, .semibold)).padding(20)
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let a = analysis, !(a.items.isEmpty && a.findings.isEmpty) { results(a) } else { dropZone }
                    if let error { FindingRow(finding: .init(.blocking, error)) }
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }
            Hairline()
            HStack {
                if let busy { ProgressView().controlSize(.small); Text(busy).font(.ui(12)).foregroundStyle(Color.muted).lineLimit(1) }
                Spacer()
                Button("Cancel") { work?.cancel(); dismiss() }.buttonStyle(FlatButton()).keyboardShortcut(.cancelAction)
                Button("Import", action: run).buttonStyle(FlatButton(primary: true)).keyboardShortcut(.defaultAction)
                    .disabled(busy != nil || analysis?.items.contains(where: \.selected) != true)
            }.padding(16)
        }
        .frame(width: 600, height: 560).background(Color.paper)
        .onAppear {
            if let t = request.target { target = .existing(t) } else if let s = model.selection, model.profile(s)?.images.isEmpty == true { target = .existing(s) }
            if !request.urls.isEmpty { inspect(request.urls) }
        }
        .onDisappear { work?.cancel() }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data, .folder], allowsMultipleSelection: true) { if case .success(let u) = $0 { inspect(u) } }
    }

    private var dropZone: some View {
        VStack(spacing: 10) {
            Text("Drop images, a ROM zip or a folder here").font(.ui(14, .medium))
            Text("img, raw, qcow2, zip and payload.bin. Nothing is copied until you confirm.").font(.ui(12)).foregroundStyle(Color.muted)
            Button("Choose Files…") { choosing = true }.buttonStyle(FlatButton()).disabled(busy != nil)
        }
        .frame(maxWidth: .infinity).frame(height: 220)
        .background(dropping ? Color.wash : .paper, in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(dropping ? Color.ink : .hairline, style: .init(lineWidth: 1, dash: [5, 4])) }
        .dropDestination(for: URL.self) { u, _ in inspect(u); return true } isTargeted: { dropping = $0 }
    }

    @ViewBuilder private func results(_ a: ImportAnalysis) -> some View {
        if !a.items.isEmpty {
            Picker("Add to", selection: $target) {
                ForEach(OEMPreset.all) { Text("New \($0.name) VM").tag(Target.new($0.id)) }
                Divider()
                ForEach(model.profiles.filter { !model.session($0.id).isActive }) { Text($0.name).tag(Target.existing($0.id)) }
            }
            .font(.ui(13))
            .onChange(of: target) { select() }
        }
        if !a.findings.isEmpty {
            VStack(alignment: .leading, spacing: 10) { ForEach(a.findings) { FindingRow(finding: $0) } }
        }
        VStack(spacing: 0) {
            ForEach(a.items) { item in
                Toggle(isOn: Binding { item.selected } set: { v in
                    if let i = analysis?.items.firstIndex(where: { $0.id == item.id }) { analysis?.items[i].selected = v }
                }) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.report.name).font(.ui(13, .medium))
                            Text(detail(item.report)).font(.ui(11)).foregroundStyle(Color.muted).lineLimit(3)
                        }
                        Spacer()
                        Text(formatBytes(item.report.size)).font(.ui(12)).foregroundStyle(Color.muted).monospacedDigit()
                    }
                }
                .toggleStyle(.checkbox).padding(.horizontal, 12).padding(.vertical, 8)
                if item.id != a.items.last?.id { Hairline() }
            }
        }
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.hairline) }
        Button("Choose Different Files…") { choosing = true }.buttonStyle(FlatButton()).disabled(busy != nil)
    }

    private func detail(_ r: ImageReport) -> String {
        var s = [r.format.rawValue]
        if r.content != .unknown { s.append(r.content.rawValue) }
        if [.superPartition, .ext4, .erofs, .gptDisk, .boot, .kernel].contains(r.content), r.format != .payload { s.append(r.architecture.rawValue) }
        return s.joined(separator: ", ") + (r.partitions.isEmpty ? "" : ". Contains " + r.partitions.joined(separator: ", "))
    }

    /// Onto a VM that already has a base, only system-side partitions are preselected.
    private func select() {
        guard var a = analysis else { return }
        var layering = false
        if case .existing(let id) = target, let p = model.profile(id) { layering = p.images.partitions["super"] != nil }
        for i in a.items.indices { a.items[i].selected = !layering || ROMImporter.isSystemSide(a.items[i]) }
        analysis = a
    }

    private func inspect(_ urls: [URL]) {
        work?.cancel(); error = nil; analysis = nil; busy = "Inspecting images"
        work = Task {
            do {
                let job = Task.detached { try await ROMImporter.analyze(urls) }
                analysis = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                select()
            } catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
            if !Task.isCancelled { busy = nil }
        }
    }

    private func run() {
        guard let items = analysis?.items, let dir = model.imagesDirectory else { return }
        var profile: VMProfile
        switch target {
        case .new(let id):
            guard let preset = OEMPreset.named(id) else { return }
            profile = preset.makeProfile()
        case .existing(let id):
            guard let p = model.profile(id) else { return }
            profile = p
        }
        if case .new(let id) = target, let preset = OEMPreset.named(id) {
            model.create(preset)
            if let p = model.profile(model.selection) { profile = p; target = .existing(p.id) }
        }
        busy = "Starting"; error = nil
        let base = profile
        work = Task {
            do {
                let job = Task.detached {
                    try await ROMImporter.run(items, into: base, imagesDir: dir) { t in Task { @MainActor in if busy != nil { busy = t } } }
                }
                var p = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                // A lone complete disk has no separate kernel, so it can only start through UEFI.
                if p.images.diskPath != nil, p.boot.kernelPath == nil, p.images.partitions["boot"] == nil { p.boot.mode = .efi }
                model.save(p); model.selection = p.id
                dismiss()
            } catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
            busy = nil
        }
    }
}
