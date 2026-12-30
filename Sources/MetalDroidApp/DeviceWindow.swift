import AppKit
import MetalDroidCore
import SwiftUI

/// A window that is just the device: no title bar, no background, only what the phone covers.
final class DeviceWindow: NSWindow {
    let device: UUID
    init(_ device: UUID) {
        self.device = device
        super.init(contentRect: .zero, styleMask: [.borderless, .resizable, .miniaturizable, .closable], backing: .buffered, defer: false)
        isOpaque = false; backgroundColor = .clear; hasShadow = true
        isReleasedWhenClosed = false; tabbingMode = .disallowed; animationBehavior = .none
        collectionBehavior = [.fullScreenNone, .managed]
    }
    // Borderless windows refuse both by default.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func performClose(_ sender: Any?) { DeviceWindows.shared.close(device) }
    override func validateMenuItem(_ m: NSMenuItem) -> Bool { m.action == #selector(performClose(_:)) || super.validateMenuItem(m) }
}

/// Opens, sizes and animates device windows and their logs.
@MainActor
final class DeviceWindows: NSObject, NSWindowDelegate {
    static let shared = DeviceWindows()
    /// Room beside the phone for the controls that slide out, and around it for the side buttons.
    static let strip: CGFloat = 58, margin: CGFloat = 5
    private var windows: [UUID: DeviceWindow] = [:]
    private var logs: [UUID: NSWindow] = [:]
    private var model: AppModel { .shared }
    private var still: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    // MARK: Size

    /// Upright screen size over its width, and the frame that goes with it.
    private static func shape(_ d: DisplayConfig) -> (aspect: CGFloat, frame: DeviceFrame) {
        (CGFloat(max(1, d.height)) / CGFloat(max(1, d.width)), .matching(d))
    }
    static func windowSize(screenWidth w: CGFloat, _ d: DisplayConfig, turned: Bool) -> CGSize {
        let (a, f) = shape(d), o = f.outer(CGSize(width: w, height: w * a))
        let phone = turned ? CGSize(width: o.height, height: o.width) : o
        return CGSize(width: phone.width + strip + margin, height: phone.height + margin * 2)
    }
    /// The largest upright screen width that fits a window of this size.
    static func screenWidth(in s: CGSize, _ d: DisplayConfig, turned: Bool) -> CGFloat {
        let (a, f) = shape(d), edge = 2 * (f.bezel + f.metal)
        let room = CGSize(width: s.width - strip - margin, height: s.height - margin * 2)
        let across = 1 + edge, along = a + edge
        return max(80, turned ? min(room.width / along, room.height / across) : min(room.width / across, room.height / along))
    }
    private func display(_ id: UUID) -> DisplayConfig {
        let s = model.session(id)
        return s.isActive ? s.profile.display : (model.profile(id) ?? s.profile).display
    }
    private func turned(_ id: UUID) -> Bool { model.session(id).turns & 1 == 1 }

    // MARK: Showing

    func isOpen(_ id: UUID) -> Bool { windows[id] != nil }

    func show(_ id: UUID) {
        if let w = windows[id] { w.makeKeyAndOrderFront(nil); return }
        let w = DeviceWindow(id), d = display(id)
        w.title = model.profile(id)?.name ?? "Device"
        w.delegate = self
        let host = NSHostingView(rootView: DeviceView(id: id).environment(model).tint(.white))
        host.sizingOptions = []
        w.contentView = host
        windows[id] = w
        applyAppearance()
        let area = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let saved = UserDefaults.standard.double(forKey: "deviceWidth")
        let fit = Self.screenWidth(in: CGSize(width: area.width * 0.9, height: min(area.height * 0.94, 940)), d, turned: turned(id))
        let size = Self.windowSize(screenWidth: saved > 0 ? min(saved, fit * 1.05) : fit, d, turned: turned(id))
        // Centers the phone itself, not the empty strip beside it.
        let shift = CGFloat(windows.count - 1) * 36
        let end = CGRect(x: area.midX - (size.width - Self.strip) / 2 + shift, y: area.midY - size.height / 2, width: size.width, height: size.height).integral
        NSApp.addWindowsItem(w, title: w.title, filename: false)
        if still { w.setFrame(end, display: true); w.makeKeyAndOrderFront(nil); return }
        w.setFrame(Self.scaled(end, 0.86), display: true)
        w.alphaValue = 0
        w.makeKeyAndOrderFront(nil)
        animate(0.42, .init(controlPoints: 0.2, 1.25, 0.35, 1)) { w.animator().setFrame(end, display: true); w.animator().alphaValue = 1 }
    }

    /// Hides the device. The VM keeps running.
    func close(_ id: UUID) {
        guard let w = windows.removeValue(forKey: id) else { return }
        model.session(id).savePreview()
        if model.frontDevice == id { model.frontDevice = nil }
        NSApp.removeWindowsItem(w)
        let finish = { @MainActor in w.orderOut(nil); w.contentView = nil; w.delegate = nil }
        if still { finish(); return }
        animate(0.2, .init(name: .easeIn), { w.animator().setFrame(Self.scaled(w.frame, 0.9), display: true); w.animator().alphaValue = 0 }, then: finish)
    }

    /// Turns the window with the picture. The phone fades across, since no window can rotate.
    func turn(_ id: UUID) {
        guard let w = windows[id] else { return }
        let d = display(id), t = turned(id), old = w.frame
        let wide = Self.screenWidth(in: old.size, d, turned: !t)
        var size = Self.windowSize(screenWidth: wide, d, turned: t)
        let area = (w.screen ?? NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        if size.width > area.width || size.height > area.height {
            size = Self.windowSize(screenWidth: Self.screenWidth(in: area.size, d, turned: t), d, turned: t)
        }
        var end = CGRect(x: old.midX - size.width / 2, y: old.midY - size.height / 2, width: size.width, height: size.height)
        end.origin.x = min(max(end.minX, area.minX), area.maxX - end.width); end.origin.y = min(max(end.minY, area.minY), area.maxY - end.height)
        w.setFrame(end.integral, display: true)
        w.invalidateShadow()
        guard !still else { return }
        w.alphaValue = 0
        animate(0.28, .init(name: .easeOut)) { w.animator().alphaValue = 1 }
    }

    /// `step` above 1 grows, below 1 shrinks, nil returns to the size that fits the screen.
    func resize(_ id: UUID, _ step: CGFloat?) {
        guard let w = windows[id] else { return }
        let d = display(id), t = turned(id), area = (w.screen ?? NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let most = Self.screenWidth(in: area.size, d, turned: t)
        let new = min(most, max(180, step.map { Self.screenWidth(in: w.frame.size, d, turned: t) * $0 } ?? most * 0.94))
        let size = Self.windowSize(screenWidth: new, d, turned: t)
        let end = CGRect(x: w.frame.midX - size.width / 2, y: w.frame.midY - size.height / 2, width: size.width, height: size.height).integral
        UserDefaults.standard.set(Double(new), forKey: "deviceWidth")
        if still { w.setFrame(end, display: true) } else { animate(0.24, .init(controlPoints: 0.2, 0.9, 0.3, 1)) { w.animator().setFrame(end, display: true) } }
    }

    func minimize(_ id: UUID) { windows[id]?.miniaturize(nil) }

    private static func scaled(_ r: CGRect, _ s: CGFloat) -> CGRect { r.insetBy(dx: r.width * (1 - s) / 2, dy: r.height * (1 - s) / 2) }
    private func animate(_ time: Double, _ curve: CAMediaTimingFunction, _ f: () -> Void, then: (@MainActor () -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup { c in
            c.duration = time; c.timingFunction = curve; f()
        } completionHandler: { MainActor.assumeIsolated { then?() } }
    }

    // MARK: Logs

    func toggleLogs(_ id: UUID) {
        if let w = logs[id] { if w.isMiniaturized { w.deminiaturize(nil) } else { w.close() }; return }
        let w = NSWindow(contentRect: .init(x: 0, y: 0, width: 760, height: 460), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "\(model.profile(id)?.name ?? "Device") Logs"
        w.isReleasedWhenClosed = false; w.minSize = .init(width: 480, height: 280)
        w.contentView = NSHostingView(rootView: ConsoleDrawer(session: model.session(id)).environment(model).tint(.ink))
        w.delegate = self
        logs[id] = w
        model.session(id).logsOpen = true
        applyAppearance(); w.center(); w.makeKeyAndOrderFront(nil)
    }

    func applyAppearance() {
        let a: NSAppearance? = switch model.settings.appearance { case "light": .init(named: .aqua); case "dark": .init(named: .darkAqua); default: nil }
        logs.values.forEach { $0.appearance = a }
        windows.values.forEach { $0.appearance = .init(named: .darkAqua) }
    }

    // MARK: Window delegate

    func windowDidBecomeKey(_ n: Notification) {
        model.frontDevice = (n.object as? DeviceWindow)?.device ?? logs.first { $0.value === n.object as? NSWindow }?.key
    }
    func windowWillClose(_ n: Notification) {
        guard let id = logs.first(where: { $0.value === n.object as? NSWindow })?.key else { return }
        logs[id] = nil; model.session(id).logsOpen = false
        if model.frontDevice == id { model.frontDevice = nil }
    }
    func windowWillResize(_ w: NSWindow, to s: NSSize) -> NSSize {
        guard let id = (w as? DeviceWindow)?.device else { return s }
        let d = display(id), t = turned(id), now = w.frame.size
        // Follow whichever side is being dragged.
        let byWidth = abs(s.width - now.width) > abs(s.height - now.height)
        let room = byWidth ? CGSize(width: s.width, height: 100_000) : CGSize(width: 100_000, height: s.height)
        return Self.windowSize(screenWidth: max(180, Self.screenWidth(in: room, d, turned: t)), d, turned: t)
    }
    func windowDidEndLiveResize(_ n: Notification) {
        guard let w = n.object as? DeviceWindow else { return }
        w.invalidateShadow()
        UserDefaults.standard.set(Double(Self.screenWidth(in: w.frame.size, display(w.device), turned: turned(w.device))), forKey: "deviceWidth")
    }
}
