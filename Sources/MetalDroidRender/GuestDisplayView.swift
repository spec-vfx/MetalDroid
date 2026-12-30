import AppKit
import MetalDroidCore
import QuartzCore

/// Shows a Framebuffer through CAMetalDisplayLink and turns mouse, trackpad and keyboard input into guest events.
@MainActor
public final class GuestDisplayView: NSView, @preconcurrency CAMetalDisplayLinkDelegate {
    public var framebuffer: Framebuffer? { didSet { needsFrame = true } }
    public var scaling = ScalingMode.nativeHiDPI { didSet { needsFrame = true } }
    /// How far the device is turned, counterclockwise.
    public var quarterTurns = 0 { didSet { needsFrame = true } }
    public var refreshRate = 60 { didSet { if refreshRate != oldValue { applyRate() } } }
    public var stats: FrameStats?
    public var onTouch: (([TouchPoint]) -> Void)?
    public var onKey: ((_ qcode: String, _ down: Bool) -> Void)?
    /// Answers Edit > Paste while the screen has focus.
    public var onPaste: (() -> Void)?

    private let renderer: MetalRenderer
    private let metalLayer = CAMetalLayer()
    private var link: CAMetalDisplayLink?
    private var needsFrame = true
    private var occlusion: NSObjectProtocol?

    public init(renderer: MetalRenderer) {
        self.renderer = renderer
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Android screen")
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    public override func makeBackingLayer() -> CALayer {
        metalLayer.device = renderer.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = .black
        return metalLayer
    }

    // MARK: Presentation

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate(); link = nil
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        occlusion = nil
        guard let window else { return }
        // macOS may drop what was drawn while the window was hidden, and a still screen sends nothing new.
        occlusion = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsFrame = true }
        }
        resizeDrawable()
        let l = CAMetalDisplayLink(metalLayer: metalLayer)
        l.delegate = self
        l.add(to: .main, forMode: .common)
        link = l
        applyRate()
        window.makeFirstResponder(self)
    }
    public override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); resizeDrawable() }
    public override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); resizeDrawable() }

    private func resizeDrawable() {
        let s = window?.backingScaleFactor ?? 2
        metalLayer.contentsScale = s
        let size = CGSize(width: bounds.width * s, height: bounds.height * s)
        if size.width >= 1, size.height >= 1, size != metalLayer.drawableSize { metalLayer.drawableSize = size }
        needsFrame = true
    }
    private func applyRate() {
        let r = Float(refreshRate)
        link?.preferredFrameRateRange = CAFrameRateRange(minimum: min(30, r), maximum: r, preferred: r)
    }

    public func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        guard let fb = framebuffer else { return }
        if renderer.draw(fb, to: update.drawable, size: metalLayer.drawableSize, mode: scaling, turns: quarterTurns, force: needsFrame) {
            needsFrame = false
            stats?.presented(at: update.targetPresentationTimestamp)
        }
        stats?.tick(now: CACurrentMediaTime(), guestFrames: fb.frameCount)
    }

    // MARK: Touch

    private var dragging = false
    private var swipe: CGPoint?
    private var swipeEnd: DispatchWorkItem?
    private var pinch: (center: CGPoint, spread: Double)?

    private func guestPoint(_ e: NSEvent, clamp: Bool) -> CGPoint? {
        guard let fb = framebuffer else { return nil }
        let p = convert(e.locationInWindow, from: nil), s = metalLayer.contentsScale
        let size = fb.size
        let turned = quarterTurns & 1 == 1
        let r = ViewportLayout.rect(guest: CGSize(width: turned ? size.height : size.width, height: turned ? size.width : size.height), drawable: metalLayer.drawableSize, mode: scaling)
        return ViewportLayout.normalize(CGPoint(x: p.x * s, y: (bounds.height - p.y) * s), in: r, clamp: clamp).map { ViewportLayout.unturn($0, quarterTurns) }
    }
    private func touch(_ p: CGPoint, _ phase: TouchPoint.Phase) { onTouch?([.init(slot: 0, x: p.x, y: p.y, phase: phase)]) }

    public override var acceptsFirstResponder: Bool { true }
    public override var mouseDownCanMoveWindow: Bool { false }
    @objc public func paste(_ sender: Any?) { onPaste?() }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        endSwipe()
        guard let p = guestPoint(e, clamp: false) else { return }
        dragging = true
        touch(p, .began)
    }
    public override func mouseDragged(with e: NSEvent) {
        if dragging, let p = guestPoint(e, clamp: true) { touch(p, .moved) }
    }
    public override func mouseUp(with e: NSEvent) {
        guard dragging, let p = guestPoint(e, clamp: true) else { return }
        dragging = false
        touch(p, .ended)
    }

    /// Two-finger scroll becomes a one-finger drag. Momentum is dropped because Android adds its own fling.
    public override func scrollWheel(with e: NSEvent) {
        guard e.momentumPhase.isEmpty, !dragging, pinch == nil else { return }
        if swipe == nil {
            guard let p = guestPoint(e, clamp: false), e.scrollingDeltaX != 0 || e.scrollingDeltaY != 0 else { return }
            swipe = p
            touch(p, .began)
        }
        let gain = e.hasPreciseScrollingDeltas ? 1.0 : 12.0
        if var p = swipe, bounds.width > 0, bounds.height > 0 {
            let dx = e.scrollingDeltaX * gain / bounds.width, dy = e.scrollingDeltaY * gain / bounds.height
            let zero = ViewportLayout.unturn(.zero, quarterTurns), moved = ViewportLayout.unturn(CGPoint(x: dx, y: dy), quarterTurns)
            p.x = min(1, max(0, p.x + moved.x - zero.x))
            p.y = min(1, max(0, p.y + moved.y - zero.y))
            swipe = p
            touch(p, .moved)
        }
        swipeEnd?.cancel()
        if e.phase == .ended || e.phase == .cancelled { endSwipe() }
        else if e.phase.isEmpty {
            // Mouse wheels never report an end.
            let w = DispatchWorkItem { [weak self] in self?.endSwipe() }
            swipeEnd = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: w)
        }
    }
    private func endSwipe() {
        swipeEnd?.cancel()
        if let p = swipe { touch(p, .ended); swipe = nil }
    }

    public override func magnify(with e: NSEvent) {
        if e.phase == .began {
            endSwipe()
            guard let c = guestPoint(e, clamp: false) else { return }
            pinch = (c, 0.12)
            sendPinch(.began)
        } else if pinch != nil {
            pinch!.spread = min(0.45, max(0.02, pinch!.spread * (1 + e.magnification)))
            let done = e.phase == .ended || e.phase == .cancelled
            sendPinch(done ? .ended : .moved)
            if done { pinch = nil }
        }
    }
    private func sendPinch(_ phase: TouchPoint.Phase) {
        guard let p = pinch else { return }
        onTouch?([.init(slot: 0, x: p.center.x, y: p.center.y - p.spread, phase: phase),
                  .init(slot: 1, x: p.center.x, y: p.center.y + p.spread, phase: phase)])
    }

    // MARK: Keyboard

    private var modifiers: NSEvent.ModifierFlags = []

    public override func keyDown(with e: NSEvent) {
        // Command shortcuts belong to the Mac app.
        guard !e.modifierFlags.contains(.command), let q = KeyMap.qcode[e.keyCode] else { return super.keyDown(with: e) }
        onKey?(q, true)
    }
    public override func keyUp(with e: NSEvent) { if let q = KeyMap.qcode[e.keyCode] { onKey?(q, false) } }
    public override func flagsChanged(with e: NSEvent) {
        for (flag, q) in [(NSEvent.ModifierFlags.shift, "shift"), (.control, "ctrl"), (.option, "alt")]
        where e.modifierFlags.contains(flag) != modifiers.contains(flag) {
            onKey?(q, e.modifierFlags.contains(flag))
        }
        modifiers = e.modifierFlags
    }
    public override func resignFirstResponder() -> Bool {
        for (flag, q) in [(NSEvent.ModifierFlags.shift, "shift"), (.control, "ctrl"), (.option, "alt")] where modifiers.contains(flag) {
            onKey?(q, false)
        }
        modifiers = []
        return super.resignFirstResponder()
    }
}

/// macOS virtual key codes to QEMU key names. Escape is Back, as in Android's own emulator.
enum KeyMap {
    static let qcode: [UInt16: String] = [
        0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v", 11: "b", 12: "q", 13: "w", 14: "e",
        15: "r", 16: "y", 17: "t", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "equal", 25: "9", 26: "7",
        27: "minus", 28: "8", 29: "0", 30: "bracket_right", 31: "o", 32: "u", 33: "bracket_left", 34: "i", 35: "p", 36: "ret",
        37: "l", 38: "j", 39: "apostrophe", 40: "k", 41: "semicolon", 42: "backslash", 43: "comma", 44: "slash", 45: "n",
        46: "m", 47: "dot", 48: "tab", 49: "spc", 50: "grave_accent", 51: "backspace", 53: "ac_back", 115: "home", 116: "pgup",
        117: "delete", 119: "end", 121: "pgdn", 123: "left", 124: "right", 125: "down", 126: "up",
    ]
}
