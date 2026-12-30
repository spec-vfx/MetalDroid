import CoreGraphics
import MetalDroidCore

/// Where the guest image lands inside the drawable, in pixels.
public enum ViewportLayout {
    public static func rect(guest: CGSize, drawable: CGSize, mode: ScalingMode) -> CGRect {
        guard guest.width > 0, guest.height > 0, drawable.width > 0, drawable.height > 0 else { return .zero }
        let fit = min(drawable.width / guest.width, drawable.height / guest.height)
        // Whole-number steps only: 1x, 2x, 3x going up, 1/2, 1/3 going down.
        let scale = mode != .pixelPerfect ? fit : fit >= 1 ? fit.rounded(.down) : 1 / (1 / fit).rounded(.up)
        let w = (guest.width * scale).rounded(), h = (guest.height * scale).rounded()
        return CGRect(x: ((drawable.width - w) / 2).rounded(.down), y: ((drawable.height - h) / 2).rounded(.down), width: w, height: h)
    }

    /// The guest always draws in its natural orientation. When the device is turned, this finds the guest position
    /// under a position on the turned picture. Both run 0...1 from the top left; turns are counterclockwise.
    public static func unturn(_ p: CGPoint, _ quarterTurns: Int) -> CGPoint {
        switch quarterTurns & 3 {
        case 1: CGPoint(x: 1 - p.y, y: p.x)
        case 2: CGPoint(x: 1 - p.x, y: 1 - p.y)
        case 3: CGPoint(x: p.y, y: 1 - p.x)
        default: p
        }
    }

    /// Maps a drawable-space point (origin top-left) to 0...1 guest coordinates; nil outside unless clamped.
    public static func normalize(_ p: CGPoint, in r: CGRect, clamp: Bool) -> CGPoint? {
        guard r.width > 0, r.height > 0, clamp || r.contains(p) else { return nil }
        return CGPoint(x: min(1, max(0, (p.x - r.minX) / r.width)), y: min(1, max(0, (p.y - r.minY) / r.height)))
    }
}
