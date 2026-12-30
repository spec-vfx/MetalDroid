import CoreText
import MetalDroidCore
import SwiftUI

/// Newer SDKs also ship @State as a macro, whose plugin comes only with full Xcode.
/// The alias picks the property wrapper, so the package builds with Command Line Tools too.
typealias ViewState<Value> = SwiftUI.State<Value>

/// Two colors and their opacities. Red appears only on errors.
extension Color {
    static let paper = Color(nsColor: NSColor(name: nil) { $0.isDark ? .black : .white })
    static let ink = Color(nsColor: NSColor(name: nil) { $0.isDark ? NSColor(white: 0.93, alpha: 1) : NSColor(white: 0.07, alpha: 1) })
    static let muted = Color(nsColor: NSColor(name: nil) { NSColor(white: $0.isDark ? 0.60 : 0.42, alpha: 1) })
    static let hairline = Color(nsColor: NSColor(name: nil) { NSColor(white: $0.isDark ? 0.18 : 0.90, alpha: 1) })
    static let wash = Color(nsColor: NSColor(name: nil) { NSColor(white: $0.isDark ? 0.07 : 0.965, alpha: 1) })
    static let alarm = Color(nsColor: NSColor(name: nil) { $0.isDark ? NSColor(red: 1, green: 0.42, blue: 0.40, alpha: 1) : NSColor(red: 0.78, green: 0.10, blue: 0.10, alpha: 1) })
}
private extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}

extension Font {
    /// Geist, bundled under the SIL Open Font License. Falls back to the system font.
    private static let hasGeist: Bool = {
        let name = "Geist-Variable.woff2"
        let folders = [Bundle.main.resourceURL?.appendingPathComponent("MetalDroid_MetalDroidApp.bundle/Contents/Resources/Resources"),
                       Bundle.main.resourceURL?.appendingPathComponent("MetalDroid_MetalDroidApp.bundle/Resources"),
                       Bundle.main.bundleURL.appendingPathComponent("MetalDroid_MetalDroidApp.bundle/Contents/Resources/Resources"),
                       Bundle.main.bundleURL.appendingPathComponent("MetalDroid_MetalDroidApp.bundle/Resources")]
        guard let u = folders.compactMap({ $0?.appendingPathComponent(name) }).first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { return false }
        return CTFontManagerRegisterFontsForURL(u as CFURL, .process, nil) && NSFont(name: "Geist", size: 12) != nil
    }()
    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        hasGeist ? .custom("Geist", size: size).weight(weight) : .system(size: size, weight: weight)
    }
}

extension Animation {
    /// One spring for things that move, a tighter one for things under the pointer.
    static let glide = Animation.spring(response: 0.5, dampingFraction: 0.78)
    static let touch = Animation.spring(response: 0.26, dampingFraction: 0.68)
}

struct PillButton: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration c: Configuration) -> some View { Pill(c: c, primary: primary, enabled: enabled) }

    private struct Pill: View {
        let c: Configuration, primary: Bool, enabled: Bool
        @ViewState private var hover = false
        var body: some View {
            c.label
                .font(.ui(13, .medium)).lineLimit(1)
                .padding(.horizontal, 16).frame(height: 32)
                .foregroundStyle(primary ? Color.paper : .ink)
                .background(primary ? Color.ink : hover && enabled ? .hairline : .wash, in: .capsule)
                .opacity(enabled ? 1 : 0.4)
                .scaleEffect(c.isPressed ? 0.94 : hover && enabled ? 1.04 : 1)
                .animation(.touch, value: c.isPressed).animation(.touch, value: hover)
                .contentShape(.capsule).onHover { hover = $0 }
        }
    }
}

/// Quiet rectangular button for dense settings.
struct FlatButton: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration c: Configuration) -> some View {
        c.label
            .font(.ui(12, .medium)).lineLimit(1)
            .padding(.horizontal, 11).frame(height: 28)
            .foregroundStyle(primary ? Color.paper : .ink)
            .background(primary ? Color.ink : c.isPressed ? .hairline : .paper, in: .rect(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(primary ? Color.ink : .hairline) }
            .opacity(!enabled ? 0.4 : c.isPressed && primary ? 0.8 : 1)
            .scaleEffect(c.isPressed ? 0.97 : 1).animation(.touch, value: c.isPressed)
            .contentShape(.rect)
    }
}

struct IconButton: View {
    let title: String, symbol: String
    var active = false
    let action: () -> Void
    @ViewState private var hover = false
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13))
                .frame(width: 28, height: 28)
                .foregroundStyle(Color.ink.opacity(enabled ? 1 : 0.35))
                .background(active || (hover && enabled) ? Color.hairline : .clear, in: .rect(cornerRadius: 7))
                .contentShape(.rect)
        }
        .buttonStyle(.plain).help(title).accessibilityLabel(title)
        .onHover { hover = $0 }.animation(.touch, value: hover)
    }
}

struct Hairline: View {
    var vertical = false
    var body: some View { Color.hairline.frame(width: vertical ? 1 : nil, height: vertical ? nil : 1) }
}

struct FindingRow: View {
    let finding: Finding
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: finding.level == .blocking ? "xmark.octagon" : finding.level == .warning ? "exclamationmark.triangle" : "info.circle")
                .foregroundStyle(finding.level == .blocking ? Color.alarm : .muted)
                .accessibilityLabel(finding.level == .blocking ? "Problem" : finding.level == .warning ? "Warning" : "Note")
            Text(finding.text).foregroundStyle(finding.level == .info ? Color.muted : .ink)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .font(.ui(12))
    }
}

func copyToClipboard(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

struct CopyButton: View {
    let text: String
    @ViewState private var copied = false
    var body: some View {
        Button(copied ? "Copied" : "Copy") {
            copyToClipboard(text); copied = true
            Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
        }.buttonStyle(FlatButton())
    }
}
