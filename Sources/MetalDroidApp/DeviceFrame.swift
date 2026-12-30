import MetalDroidCore
import SwiftUI

/// The outside of a phone, in fractions of its screen's width.
struct DeviceFrame: Equatable {
    enum Key: Equatable { case power, volume }
    struct SideButton: Equatable { let key: Key; /// Center and length, as fractions of the height.
        let at, length: CGFloat }
    var corner: CGFloat = 0.125, bezel: CGFloat = 0.028, metal: CGFloat = 0.014
    var camera: CGFloat = 0.052, cameraY: CGFloat = 0.066
    var light = Color(white: 0.46), dark = Color(white: 0.17)
    /// All on the right edge.
    var buttons = [SideButton(key: .volume, at: 0.255, length: 0.115), SideButton(key: .power, at: 0.375, length: 0.062)]

    static func matching(_ d: DisplayConfig) -> DeviceFrame {
        switch ResolutionPreset.all.first(where: { $0.width == d.width && $0.height == d.height })?.name {
        case "Pixel 9 / 10", "Pixel 9 / 10 Pro":
            // Google puts the power button above the volume keys.
            DeviceFrame(corner: 0.145, bezel: 0.034, metal: 0.018, camera: 0.05, cameraY: 0.062, light: Color(white: 0.58), dark: Color(white: 0.24),
                        buttons: [.init(key: .power, at: 0.275, length: 0.058), .init(key: .volume, at: 0.40, length: 0.12)])
        case "Xiaomi 15", "Xiaomi 18":
            DeviceFrame(corner: 0.135, bezel: 0.022, metal: 0.017, camera: 0.05, light: Color(white: 0.52), dark: Color(white: 0.2))
        default: DeviceFrame()
        }
    }
    /// Space the frame adds on each side of the screen.
    func edge(_ width: CGFloat) -> CGFloat { width * (bezel + metal) }
    func outer(_ screen: CGSize) -> CGSize {
        let e = edge(min(screen.width, screen.height)) * 2
        return CGSize(width: screen.width + e, height: screen.height + e)
    }
}

/// A phone around `content`. `screen` is the upright screen size; turning the phone turns the frame and leaves
/// the content level, because the renderer turns the picture itself.
struct DeviceShell<Content: View>: View {
    let frame: DeviceFrame, screen: CGSize
    var turns = 0
    var press: ((DeviceFrame.Key, Bool) -> Void)?
    @ViewBuilder let content: Content

    var body: some View {
        let sideways = turns & 1 == 1
        let inner = sideways ? CGSize(width: screen.height, height: screen.width) : screen
        let outer = frame.outer(inner)
        ZStack {
            ShellBack(frame: frame, screen: screen, press: press).rotationEffect(.degrees(Double(turns) * -90))
            content.frame(width: inner.width, height: inner.height)
                .clipShape(.rect(cornerRadius: screen.width * frame.corner, style: .continuous))
            ShellFront(frame: frame, screen: screen).rotationEffect(.degrees(Double(turns) * -90)).allowsHitTesting(false)
        }
        .frame(width: outer.width, height: outer.height)
    }
}

private struct ShellBack: View {
    let frame: DeviceFrame, screen: CGSize
    let press: ((DeviceFrame.Key, Bool) -> Void)?
    var body: some View {
        let w = screen.width, size = frame.outer(screen), radius = w * (frame.corner + frame.bezel + frame.metal)
        ZStack {
            ForEach(Array(frame.buttons.enumerated()), id: \.offset) { _, b in
                HardwareButton(frame: frame, button: b, height: size.height, width: w, press: press)
                    .offset(x: size.width / 2, y: (b.at - 0.5) * size.height)
            }
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(LinearGradient(stops: [.init(color: frame.light, location: 0), .init(color: frame.dark, location: 0.12), .init(color: frame.dark, location: 0.86),
                                             .init(color: frame.light, location: 1)], startPoint: .topLeading, endPoint: .bottomTrailing))
            RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
            RoundedRectangle(cornerRadius: w * (frame.corner + frame.bezel), style: .continuous).fill(.black).padding(w * frame.metal)
        }
        .frame(width: size.width, height: size.height)
    }
}

/// The front camera, which sits over the picture.
private struct ShellFront: View {
    let frame: DeviceFrame, screen: CGSize
    var body: some View {
        let w = screen.width
        ZStack(alignment: .top) {
            Color.clear
            Circle().fill(.black).overlay { Circle().fill(RadialGradient(colors: [Color(white: 0.16), .black], center: .init(x: 0.4, y: 0.35), startRadius: 0, endRadius: w * frame.camera * 0.4)).padding(w * frame.camera * 0.24) }
                .frame(width: w * frame.camera, height: w * frame.camera).offset(y: w * (frame.cameraY - frame.camera / 2))
        }
        .frame(width: w, height: screen.height)
    }
}

private struct HardwareButton: View {
    let frame: DeviceFrame, button: DeviceFrame.SideButton, height: CGFloat, width: CGFloat
    let press: ((DeviceFrame.Key, Bool) -> Void)?
    @ViewState private var down = false
    @ViewState private var hover = false
    var body: some View {
        let thick = max(5, width * 0.022)
        Capsule().fill(hover && press != nil ? frame.light : frame.dark)
            .frame(width: thick, height: button.length * height)
            .offset(x: down ? -thick * 0.28 : 0)
            .contentShape(.rect.inset(by: -4))
            .onHover { hover = $0 }
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                guard !down, press != nil else { return }
                down = true
                // The top half of the volume key is up.
                press?(button.key, g.startLocation.y < button.length * height / 2)
            }.onEnded { _ in down = false }, including: press == nil ? .none : .all)
            .animation(.touch, value: down).animation(.touch, value: hover)
            .help(press == nil ? "" : button.key == .power ? "Power" : "Volume")
            .accessibilityLabel(button.key == .power ? "Power" : "Volume").accessibilityHidden(press == nil)
    }
}
