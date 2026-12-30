import MetalDroidCore
import MetalDroidRender
import SwiftUI
import Virtualization

/// The device and nothing else. Controls slide out from behind it when the pointer reaches its right edge.
struct DeviceView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    let id: UUID
    @ViewState private var controls = false
    @ViewState private var hide: Task<Void, Never>?

    var body: some View {
        let s = model.session(id), saved = model.profile(id) ?? s.profile, p = s.isActive ? s.profile : saved
        GeometryReader { g in
            let w = DeviceWindows.screenWidth(in: g.size, p.display, turned: s.turns & 1 == 1)
            let screen = CGSize(width: w, height: w * CGFloat(p.display.height) / CGFloat(max(1, p.display.width)))
            HStack(spacing: 0) {
                DeviceShell(frame: .matching(p.display), screen: screen, turns: s.turns, press: { press($0, $1, s) }) { content(s, saved) }
                    .gesture(WindowDragGesture())
                    .contextMenu { DeviceMenu(id: id) }
                    .zIndex(1)
                ControlStrip(id: id, session: s)
                    .frame(width: DeviceWindows.strip)
                    .offset(x: controls ? 0 : -DeviceWindows.strip).opacity(controls ? 1 : 0)
                    .allowsHitTesting(controls).accessibilityHidden(!controls)
            }
            .padding(.leading, DeviceWindows.margin)
            .frame(width: g.size.width, height: g.size.height, alignment: .leading)
            .onContinuousHover { h in
                guard case .active(let at) = h else { reveal(false); return }
                // The frame's right edge, and everything beyond it.
                let edge = g.size.width - DeviceWindows.strip - w * 0.045
                reveal(at.x > edge)
            }
        }
        .animation(still ? nil : .glide, value: controls)
        .task {
            // Shows once where the controls live.
            try? await Task.sleep(for: .seconds(0.6)); controls = true
            try? await Task.sleep(for: .seconds(2.2)); if hide == nil { controls = false }
        }
        .onChange(of: s.turns) { DeviceWindows.shared.turn(id) }
        .onChange(of: s.state) { if s.state == .stopped, s.error == nil { DeviceWindows.shared.close(id) } }
    }

    private func reveal(_ on: Bool) {
        if on { hide?.cancel(); hide = nil; controls = true; return }
        guard controls, hide == nil else { return }
        hide = Task {
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { controls = false; hide = nil }
        }
    }
    private func press(_ k: DeviceFrame.Key, _ up: Bool, _ s: VMSession) {
        if !s.isActive { if k == .power { model.boot(id) }; return }
        s.press(k == .power ? .power : up ? .volumeUp : .volumeDown)
    }

    private func content(_ s: VMSession, _ p: VMProfile) -> some View {
        ZStack {
            Color.black
            display(s, p)
            if !s.hasPicture || !s.isActive { cover(s, p).transition(.opacity) }
        }
        .overlay(alignment: .topLeading) { if p.display.showStats, s.hasPicture { StatsOverlay(stats: s.stats, display: s.display) } }
        .overlay(alignment: .bottom) {
            if s.isActive, let e = s.error { Notice(text: e) { s.error = nil }.transition(.move(edge: .bottom).combined(with: .opacity)) }
        }
        .animation(.easeOut(duration: 0.45), value: s.hasPicture).animation(.glide, value: s.error)
    }

    @ViewBuilder private func display(_ s: VMSession, _ p: VMProfile) -> some View {
        let _ = s.displayVersion
        switch s.display {
        case .framebuffer(let fb): MetalViewport(framebuffer: fb, session: s, profile: p, turns: s.turns)
        case .virtualMachine(let vm): VZViewport(vm: vm)
        case .externalWindow, .none: EmptyView()
        }
    }

    private func cover(_ s: VMSession, _ p: VMProfile) -> some View {
        ZStack {
            Color.black
            VStack(spacing: 14) {
                if s.isActive {
                    Text(p.name).font(.ui(24, .semibold)).multilineTextAlignment(.center)
                    if case .externalWindow = s.display { Text("QEMU is drawing in its own window").font(.ui(12)).foregroundStyle(.white.opacity(0.6)) }
                    else { Shimmer().accessibilityLabel(s.preparing ? "Preparing" : "Starting") }
                } else {
                    Text(s.error == nil ? p.name : "It stopped").font(.ui(22, .semibold))
                    if let e = s.error {
                        ScrollView { Text(e).font(.ui(12)).foregroundStyle(.white.opacity(0.65)).multilineTextAlignment(.center).textSelection(.enabled) }.frame(maxHeight: 180).fixedSize(horizontal: false, vertical: true)
                    }
                    Button(s.error == nil ? "Start" : "Try Again") { model.boot(id) }.buttonStyle(PillButton(primary: true)).padding(.top, 6)
                    if s.error != nil { Button("Show Logs") { DeviceWindows.shared.toggleLogs(id) }.buttonStyle(PillButton()) }
                }
            }
            .foregroundStyle(.white).padding(28)
        }
        .environment(\.colorScheme, .dark)
    }
}

/// Something is happening, but nobody knows for how much longer. So no percentage.
private struct Shimmer: View {
    @Environment(\.accessibilityReduceMotion) private var still
    @ViewState private var on = false
    var body: some View {
        Capsule().fill(.white.opacity(0.16)).frame(width: 96, height: 3)
            .overlay(alignment: .leading) { Capsule().fill(.white).frame(width: 34).offset(x: still ? 31 : on ? 62 : 0) }
            .clipShape(.capsule)
            .onAppear { withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) { on = true } }
    }
}

private struct Notice: View {
    let text: String, close: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(text).font(.ui(12)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            Button(action: close) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }.buttonStyle(.plain).accessibilityLabel("Dismiss")
        }
        .foregroundStyle(.white).padding(12).background(Color(white: 0.14), in: .rect(cornerRadius: 14)).padding(14).padding(.bottom, 14)
        .task(id: text) { try? await Task.sleep(for: .seconds(7)); if !Task.isCancelled { close() } }
    }
}

private struct ControlStrip: View {
    let id: UUID, session: VMSession
    var body: some View {
        let s = session, adb = s.adbConnected
        // QEMU has hardware keys for these. Everything else goes through adb.
        let keys = s.isActive && !s.preparing && (s.profile.backend == .qemu || adb)
        VStack(spacing: 4) {
            StripButton(title: "Back", symbol: "chevron.backward") { s.press(.back) }.disabled(!keys)
            StripButton(title: "Home", symbol: "circle") { s.press(.home) }.disabled(!keys)
            StripButton(title: "Recent apps", symbol: "square") { s.press(.recents) }.disabled(!adb)
            Color.white.opacity(0.14).frame(width: 18, height: 1).padding(.vertical, 3)
            StripButton(title: "Rotate", symbol: "rotate.left") { s.rotate() }.disabled(!adb)
            StripButton(title: "Screenshot", symbol: "camera") { s.screenshot() }.disabled(!s.hasPicture)
            Menu { DeviceMenu(id: id) } label: { Image(systemName: "ellipsis").font(.system(size: 14, weight: .medium)).frame(width: 34, height: 34).contentShape(.rect) }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).foregroundStyle(.white).help("More").accessibilityLabel("More")
            StripButton(title: s.isActive ? s.stopIsForced ? "Force off" : "Turn off" : "Turn on", symbol: "power") {
                if s.isActive { s.stop() } else { AppModel.shared.boot(id) }
            }
        }
        .padding(5).background(Color(white: 0.11), in: .capsule)
        .overlay { Capsule().strokeBorder(.white.opacity(0.12)) }
    }
}

private struct StripButton: View {
    let title: String, symbol: String, action: () -> Void
    @ViewState private var hover = false
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 14, weight: .medium)).frame(width: 34, height: 34)
                .foregroundStyle(.white.opacity(enabled ? 1 : 0.3))
                .background(.white.opacity(hover && enabled ? 0.16 : 0), in: .circle).contentShape(.circle)
        }
        .buttonStyle(Squish()).help(title).accessibilityLabel(title)
        .onHover { hover = $0 }.animation(.touch, value: hover)
    }
}
struct Squish: ButtonStyle {
    func makeBody(configuration c: Configuration) -> some View { c.label.scaleEffect(c.isPressed ? 0.84 : 1).animation(.touch, value: c.isPressed) }
}

/// Everything a device can do. Used by the menu bar, the controls and a right click on the frame.
struct DeviceMenu: View {
    @Bindable private var model = AppModel.shared
    let id: UUID?
    var shortcuts = false

    var body: some View {
        let s = id.map(model.session), on = s?.isActive == true, adb = s?.adbConnected == true
        Group {
            item("Back", "[", !on) { s?.press(.back) }
            item("Home", "h", !on, [.command, .shift]) { s?.press(.home) }
            item("Recent Apps", "u", !adb) { s?.press(.recents) }
            item("Lock or Wake", "k", !on) { s?.press(.power) }
            Divider()
            item("Rotate", "r", !adb) { s?.rotate() }
            item("Save Screenshot…", "s", s?.hasPicture != true) { s?.screenshot() }
            Divider()
            item("Bigger", "=", id == nil) { DeviceWindows.shared.resize(id!, 1.12) }
            item("Smaller", "-", id == nil) { DeviceWindows.shared.resize(id!, 1 / 1.12) }
            item("Fit Screen", "0", id == nil) { DeviceWindows.shared.resize(id!, nil) }
        }
        Divider()
        item("Logs", "l", id == nil) { DeviceWindows.shared.toggleLogs(id!) }
        if let id, var p = model.profile(id) {
            Toggle("Frame Rate", isOn: .init { p.display.showStats } set: { p.display.showStats = $0; model.save(p) })
        }
        item("Settings…", nil, id == nil) { model.selection = id; model.openLibrary() }
        Divider()
        item(s?.state == .paused ? "Resume" : "Pause", "p", !on || s?.preparing == true) { s?.togglePause() }
        item("Turn Off", nil, !on) { s?.stop() }
        item("Force Off", nil, !on) { s?.forceStop() }
        if !shortcuts, let id {
            Divider()
            item("Minimize", nil, false) { DeviceWindows.shared.minimize(id) }
            item("Hide Device", nil, false) { DeviceWindows.shared.close(id) }
        }
    }
    @ViewBuilder private func item(_ t: String, _ key: KeyEquivalent?, _ off: Bool, _ mods: EventModifiers = .command, _ f: @escaping () -> Void) -> some View {
        if shortcuts, let key { Button(t, action: f).disabled(off).keyboardShortcut(key, modifiers: mods) } else { Button(t, action: f).disabled(off) }
    }
}

private struct StatsOverlay: View {
    @ObservedObject var stats: FrameStats
    let display: DisplaySource
    var body: some View {
        Group {
            if case .framebuffer = display {
                let r = stats.reading
                Text(String(format: "Guest %.0f fps, shown %.0f fps\nFrame time %.1f ms, worst %.1f ms", r.guestFPS, r.presentedFPS, r.averageMS, r.worstMS))
            } else { Text("This display doesn't report frame times") }
        }
        .font(.ui(11)).monospacedDigit().foregroundStyle(.white)
        .padding(8).background(.black.opacity(0.8), in: .rect(cornerRadius: 8)).padding(.leading, 18).padding(.top, 44).allowsHitTesting(false)
    }
}

private struct MetalViewport: NSViewRepresentable {
    let framebuffer: Framebuffer, session: VMSession, profile: VMProfile, turns: Int
    static let renderer = Result { try MetalRenderer() }

    func makeNSView(context: Context) -> NSView {
        switch Self.renderer {
        case .success(let r):
            let v = GuestDisplayView(renderer: r)
            v.stats = session.stats
            v.onTouch = { [weak session] in session?.touch($0) }
            v.onKey = { [weak session] in session?.key($0, $1) }
            return v
        case .failure(let e): return NSTextField(wrappingLabelWithString: "Metal couldn't start: \(e.localizedDescription)")
        }
    }
    func updateNSView(_ v: NSView, context: Context) {
        guard let v = v as? GuestDisplayView else { return }
        if v.framebuffer !== framebuffer { v.framebuffer = framebuffer }
        if v.scaling != profile.display.scaling { v.scaling = profile.display.scaling }
        if v.quarterTurns != turns { v.quarterTurns = turns }
        v.onPaste = profile.peripherals.clipboardPaste ? { [weak session] in session?.pasteClipboard() } : nil
        v.refreshRate = session.profile.display.refreshRate
    }
}

private struct VZViewport: NSViewRepresentable {
    let vm: VZVirtualMachine
    func makeNSView(context: Context) -> VZVirtualMachineView {
        let v = VZVirtualMachineView()
        v.capturesSystemKeys = false
        v.virtualMachine = vm
        return v
    }
    func updateNSView(_ v: VZVirtualMachineView, context: Context) { if v.virtualMachine !== vm { v.virtualMachine = vm } }
}
