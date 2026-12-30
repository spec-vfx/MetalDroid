import MetalDroidCore
import SwiftUI

/// Your phones on a shelf. Click one to turn it on.
struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @ViewState private var importing: ImportRequest?
    @ViewState private var dropping = false
    @ViewState private var wiping: UUID?
    @ViewState private var deleting: UUID?

    // Split into steps, because older Swift compilers give up on one long expression.
    var body: some View {
        prompts
            .alert("MetalDroid", isPresented: shown(model.alert) { model.alert = nil }) { Button("OK") {} } message: { Text(model.alert ?? "") }
            .confirmationDialog("Erase everything in \(name(wiping))?", isPresented: shown(wiping) { wiping = nil }, presenting: wiping) { id in
                Button("Erase", role: .destructive) { model.wipe(id) }
            } message: { id in Text(eraseText(id)) }
            .confirmationDialog("Move \(name(deleting)) to the Trash?", isPresented: shown(deleting) { deleting = nil }, presenting: deleting) { id in
                Button("Move to Trash", role: .destructive) { withAnimation(.glide) { model.trash(id) } }
            } message: { _ in Text("Its disks and snapshots go too. The system images stay in MetalDroid's Images folder.") }
    }
    private var prompts: some View {
        page
            .sheet(item: $importing) { ImportView(request: $0) }
            .sheet(item: editing) { e in
                InspectorView(id: e.id, importImages: { model.selection = nil; importing = .init(urls: [], target: e.id) })
            }
            .alert("Download \(model.pendingInstall?.recipe.name ?? "")?", isPresented: shown(model.pendingInstall) { model.pendingInstall = nil }, presenting: model.pendingInstall) { p in
                Button("Download") { model.install(p.recipe, p.vm) }.keyboardShortcut(.defaultAction)
                Button("Cancel", role: .cancel) {}
            } message: { p in Text(downloadText(p.recipe, p.bytes)) }
    }
    private var page: some View {
        VStack(spacing: 0) {
            if model.androidToolsBytes > 0 { AndroidToolsCard().padding([.horizontal, .top], 24).padding(.top, 16).transition(.move(edge: .top).combined(with: .opacity)) }
            else if !model.missingTools.isEmpty { DependencyNotice().padding([.horizontal, .top], 24).padding(.top, 16) }
            GeometryReader { g in shelf(g.size) }
            addButtons
        }
        .frame(minWidth: 640, minHeight: 480)
        .background(Color.paper).ignoresSafeArea()
        .overlay(alignment: .topTrailing) { IconButton(title: "Settings", symbol: "gearshape") { openSettings() }.padding(12).ignoresSafeArea() }
        .animation(.glide, value: model.profiles.map(\.id)).animation(.glide, value: model.androidToolsBytes > 0)
        .overlay { if dropping { dropHint } }
        .animation(.touch, value: dropping)
        .dropDestination(for: URL.self) { urls, _ in importing = .init(urls: urls); return !urls.isEmpty } isTargeted: { dropping = $0 }
        .onAppear { model.openLibrary = { openWindow(id: "library"); NSApp.activate() } }
    }
    private func shelf(_ size: CGSize) -> some View {
        let tall: CGFloat = min(440, max(200, size.height - 170))
        return ScrollView(.horizontal) {
            HStack(alignment: .center, spacing: 44) {
                if model.profiles.isEmpty {
                    ForEach(SystemRecipe.all) { r in GhostTile(recipe: r, height: tall) { model.spinUp(r) } }
                } else {
                    ForEach(model.profiles) { p in
                        PhoneTile(profile: p, height: tall, importImages: { importing = .init(urls: [], target: p.id) },
                                  wipe: { wiping = p.id }, delete: { deleting = p.id })
                            .transition(.scale(scale: 0.7).combined(with: .opacity))
                    }
                }
            }
            .padding(.horizontal, 48).frame(minWidth: size.width, minHeight: size.height)
        }
        .scrollIndicators(.never).scrollClipDisabled()
    }
    private var addButtons: some View {
        HStack(spacing: 10) {
            if !model.profiles.isEmpty {
                ForEach(SystemRecipe.all) { r in
                    Button { model.spinUp(r) } label: { Label(r.name, systemImage: "plus") }.buttonStyle(PillButton())
                        .help(r.summary).accessibilityLabel("New \(r.name)")
                }
            }
            Button("Use Your Own ROM") { importing = .init(urls: []) }.buttonStyle(PillButton())
        }
        .padding(.bottom, 28)
    }
    private var dropHint: some View {
        RoundedRectangle(cornerRadius: 20).fill(Color.paper.opacity(0.94))
            .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(Color.ink, style: .init(lineWidth: 1.5, dash: [6, 5])) }
            .overlay { Text("Drop to add this ROM").font(.ui(20, .semibold)) }
            .padding(14).transition(.scale(scale: 1.03).combined(with: .opacity))
    }

    private var editing: Binding<Editing?> {
        Binding { model.selection.flatMap { model.profile($0) }.map { Editing(id: $0.id) } } set: { model.selection = $0?.id }
    }
    private func shown<T>(_ value: T?, clear: @escaping () -> Void) -> Binding<Bool> {
        Binding { value != nil } set: { if !$0 { clear() } }
    }
    private func name(_ id: UUID?) -> String { model.profile(id)?.name ?? "this device" }
    private func eraseText(_ id: UUID) -> String {
        let efi = model.profile(id)?.boot.mode == .efi ? " A UEFI disk goes back to the image you imported." : ""
        return "Its apps, accounts and files are deleted for good.\(efi) Snapshots are kept."
    }
    private func downloadText(_ r: SystemRecipe, _ bytes: Int64) -> String {
        let source = r.system == nil ? "It comes from Google's Android build server."
            : "ColorOS comes from the AxisGSI community port on SourceForge, and the parts that make it run on a Mac come from Google."
        return "It's \(formatBytes(bytes)). \(source) It starts by itself when it's ready."
    }
    private struct Editing: Identifiable { let id: UUID }
}

/// Leans toward the pointer and gives when pressed, like something you could pick up.
private struct Tilting<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var still
    let size: CGSize, label: String, action: () -> Void
    @ViewBuilder let content: (_ hover: Bool) -> Content
    @ViewState private var at: CGPoint?

    var body: some View {
        let x = at.map { $0.x / size.width - 0.5 } ?? 0, y = at.map { $0.y / size.height - 0.5 } ?? 0
        Button(action: action) { content(at != nil) }
            .buttonStyle(Press())
            .rotation3DEffect(.degrees(still ? 0 : x * 16), axis: (0, 1, 0), perspective: 0.5)
            .rotation3DEffect(.degrees(still ? 0 : y * -9), axis: (1, 0, 0), perspective: 0.5)
            .scaleEffect(at == nil ? 1 : 1.025).offset(y: at == nil || still ? 0 : -5)
            .shadow(color: .black.opacity(at == nil ? 0.16 : 0.28), radius: at == nil ? 12 : 26, y: at == nil ? 7 : 18)
            .animation(.interactiveSpring(response: 0.32, dampingFraction: 0.7), value: at)
            .onContinuousHover { if case .active(let p) = $0 { at = p } else { at = nil } }
            .accessibilityLabel(label)
    }
    private struct Press: ButtonStyle {
        func makeBody(configuration c: Configuration) -> some View { c.label.scaleEffect(c.isPressed ? 0.955 : 1).animation(.touch, value: c.isPressed) }
    }
}

private struct PhoneTile: View {
    @Environment(AppModel.self) private var model
    let profile: VMProfile, height: CGFloat
    let importImages, wipe, delete: () -> Void

    private var recipe: SystemRecipe? { SystemRecipe.named(profile.presetID) }
    private func act() {
        if model.installs[profile.id] != nil { return }
        if !profile.images.isEmpty { model.launch(profile.id) }
        else if let recipe { model.spinUp(recipe, into: profile.id) } else { importImages() }
    }

    var body: some View {
        let s = model.session(profile.id), job = model.installs[profile.id], problem = model.installErrors[profile.id] ?? s.error
        let shape = DeviceFrame.matching(profile.display), a = CGFloat(profile.display.height) / CGFloat(max(1, profile.display.width))
        let edge = 2 * (shape.bezel + shape.metal), w = height / (a + edge), screen = CGSize(width: w, height: w * a)
        VStack(spacing: 20) {
            Tilting(size: shape.outer(screen), label: "\(verb(s)) \(profile.name)", action: act) { hover in
                DeviceShell(frame: shape, screen: screen) { face(s, job, hover, w) }
            }
            VStack(spacing: 5) {
                HStack(spacing: 6) {
                    Text(profile.name).font(.ui(16, .semibold)).lineLimit(1)
                    Menu { menu(s) } label: { Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold)).frame(width: 22, height: 20).contentShape(.rect) }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().foregroundStyle(Color.muted).accessibilityLabel("\(profile.name) options")
                }
                .padding(.leading, 28)
                Text(status(s, job)).font(.ui(12)).foregroundStyle(problem != nil && job == nil && !s.isActive ? Color.alarm : .muted).monospacedDigit()
                    .contentTransition(.numericText()).lineLimit(1).help(problem ?? "")
            }
            Group {
                if job != nil { Button("Cancel") { model.cancelInstall(profile.id) }.buttonStyle(PillButton()) }
                else { Button(verb(s), action: act).buttonStyle(PillButton(primary: !s.isActive)) }
            }
            .animation(.touch, value: s.isActive)
        }
        .frame(width: max(170, shape.outer(screen).width + 12))
        .animation(.glide, value: job).animation(.glide, value: s.state)
        .contextMenu { menu(s) }
        .popover(isPresented: .init { model.installErrors[profile.id] != nil } set: { if !$0 { model.clearInstallError(profile.id) } }, arrowEdge: .top) {
            Text(model.installErrors[profile.id] ?? "").font(.ui(12)).textSelection(.enabled).padding(16).frame(width: 280)
        }
        .onChange(of: s.isActive) { model.refreshStorage(profile.id) }
    }

    private func verb(_ s: VMSession) -> String {
        s.isActive ? "Open" : !profile.images.isEmpty ? "Start" : recipe != nil ? "Set Up" : "Add a ROM"
    }
    private func status(_ s: VMSession, _ job: InstallProgress?) -> String {
        if let job { return job.fraction.map { "\(job.text) \(Int($0 * 100))%" } ?? job.text }
        switch s.state {
        case .running: return s.stopRequested ? "Turning off" : "On"
        case .booting: return "Starting"
        case .paused: return "Paused"
        default:
            if model.installErrors[profile.id] != nil { return "Setup didn't finish" }
            if s.error != nil { return "Stopped with an error" }
            return profile.images.isEmpty ? "Not set up yet" : "Off"
        }
    }

    private func face(_ s: VMSession, _ job: InstallProgress?, _ hover: Bool, _ w: CGFloat) -> some View {
        ZStack {
            Color.black
            if let i = s.preview, job == nil {
                Image(nsImage: i).resizable().aspectRatio(contentMode: .fill).frame(width: w).opacity(s.isActive || hover ? 1 : 0.55)
            } else if job == nil {
                Text(profile.name).font(.ui(w * 0.1, .semibold)).foregroundStyle(.white.opacity(0.9)).multilineTextAlignment(.center).padding(w * 0.1)
            }
            if let job { Filling(job: job, width: w) }
            else if !s.isActive {
                Image(systemName: profile.images.isEmpty ? "arrow.down" : "power").font(.system(size: w * 0.11, weight: .semibold)).foregroundStyle(.black)
                    .frame(width: w * 0.3, height: w * 0.3).background(.white, in: .circle)
                    .scaleEffect(hover ? 1 : 0.6).opacity(hover ? 1 : 0).animation(.touch, value: hover)
                    .offset(y: s.preview == nil ? w * 0.42 : 0)
            }
        }
        .animation(.easeOut(duration: 0.25), value: hover)
    }

    @ViewBuilder private func menu(_ s: VMSession) -> some View {
        let id = profile.id, busy = s.isActive || model.installs[id] != nil
        Button("Settings…") { model.selection = id }
        Button("Logs") { DeviceWindows.shared.toggleLogs(id) }
        Button("Open ADB Shell") { model.openShell(id) }.disabled(!s.adbConnected)
        Button("Take Snapshot") { model.takeSnapshot(id) }.disabled(busy || (model.diskUsage[id] ?? 0) == 0)
        Divider()
        if s.isActive {
            Button("Turn Off") { s.stop() }
            Button("Force Off") { s.forceStop() }
            Divider()
        }
        Button("Erase…", role: .destructive, action: wipe).disabled(busy)
        Button("Move to Trash…", role: .destructive, action: delete).disabled(busy)
    }
}

/// The phone fills up as the download arrives. Steps nobody can measure pulse instead.
private struct Filling: View {
    @Environment(\.accessibilityReduceMotion) private var still
    let job: InstallProgress, width: CGFloat
    @ViewState private var pulse = false
    var body: some View {
        GeometryReader { g in
            ZStack {
                Color.white.opacity(0.92).frame(height: g.size.height * (job.fraction ?? 1)).frame(maxHeight: .infinity, alignment: .bottom)
                    .opacity(job.fraction != nil || still ? 1 : pulse ? 1 : 0.72)
                VStack(spacing: 4) {
                    if let f = job.fraction { Text("\(Int(f * 100))%").font(.ui(width * 0.2, .semibold)).monospacedDigit().contentTransition(.numericText(value: f)) }
                    Text(job.text).font(.ui(width * (job.fraction == nil ? 0.09 : 0.066), .medium))
                }
                // Stays readable whichever side of the line it is on.
                .foregroundStyle(.white).blendMode(.difference)
            }
        }
        .compositingGroup().animation(.smooth(duration: 0.5), value: job)
        .onAppear { withAnimation(.easeInOut(duration: 1).repeatForever(autoreverses: true)) { pulse = true } }
    }
}

/// A system you don't have yet.
private struct GhostTile: View {
    let recipe: SystemRecipe, height: CGFloat, action: () -> Void
    var body: some View {
        let d = OEMPreset.named(recipe.id)?.template.display ?? VMProfile().display
        let shape = DeviceFrame.matching(d), a = CGFloat(d.height) / CGFloat(d.width), w = height / (a + 2 * (shape.bezel + shape.metal))
        let screen = CGSize(width: w, height: w * a)
        VStack(spacing: 20) {
            Tilting(size: shape.outer(screen), label: "Set up \(recipe.name)", action: action) { hover in
                DeviceShell(frame: shape, screen: screen) {
                    ZStack {
                        Color.black
                        Text(recipe.name).font(.ui(w * 0.11, .semibold)).foregroundStyle(.white).offset(y: hover ? -w * 0.2 : 0)
                        Image(systemName: "arrow.down").font(.system(size: w * 0.11, weight: .semibold)).foregroundStyle(.black)
                            .frame(width: w * 0.3, height: w * 0.3).background(.white, in: .circle)
                            .scaleEffect(hover ? 1 : 0.6).opacity(hover ? 1 : 0).offset(y: w * 0.16)
                    }
                    .animation(.touch, value: hover)
                }
            }
            VStack(spacing: 5) {
                Text(recipe.name).font(.ui(16, .semibold))
                Text(recipe.summary).font(.ui(12)).foregroundStyle(Color.muted).multilineTextAlignment(.center).lineLimit(2, reservesSpace: true)
            }
            Button("Set Up", action: action).buttonStyle(PillButton(primary: true))
        }
        .frame(width: max(190, shape.outer(screen).width + 12))
    }
}

/// The first run's only step. Google's terms need a yes from whoever uses the tools.
private struct AndroidToolsCard: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Get Google's Android tools").font(.ui(15, .semibold))
                Text(model.toolsError ?? "MetalDroid needs these to run Android. \(formatBytes(model.androidToolsBytes)), straight from Google, and only once.")
                    .font(.ui(12)).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
                Link("Read Google's terms", destination: AndroidTools.termsURL).font(.ui(12, .medium)).foregroundStyle(Color.ink).underline()
            }
            Spacer(minLength: 0)
            if let p = model.toolsProgress {
                VStack(alignment: .trailing, spacing: 6) {
                    Text(p.fraction.map { "\(p.text) \($0.formatted(.percent.precision(.fractionLength(0))))" } ?? p.text).font(.ui(12, .medium)).monospacedDigit()
                    Group { if let f = p.fraction { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) } }.tint(Color.ink).frame(width: 140)
                }
                Button("Cancel") { model.cancelAndroidTools() }.buttonStyle(PillButton())
            } else {
                Button(model.toolsError == nil ? "Agree and Download" : "Try Again") { model.installAndroidTools() }.buttonStyle(PillButton(primary: true))
            }
        }
        .padding(18).background(Color.wash, in: .rect(cornerRadius: 16))
    }
}

private struct DependencyNotice: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let missing = model.missingTools
        let commands = missing.compactMap(\.installCommand).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Install \(missing.map(\.rawValue).joined(separator: " and ")) first").font(.ui(13, .medium))
                Spacer()
                Button("Check Again") { model.refreshTools() }.buttonStyle(FlatButton())
            }
            ForEach(commands, id: \.self) { c in
                HStack {
                    Text(c).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    Spacer()
                    CopyButton(text: c)
                }
            }
        }
        .padding(16).background(Color.wash, in: .rect(cornerRadius: 14))
    }
}
