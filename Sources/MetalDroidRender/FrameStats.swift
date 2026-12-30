import Combine
import Foundation
import QuartzCore

/// Measured, never estimated: guest updates and presented frames are counted separately.
@MainActor
public final class FrameStats: ObservableObject {
    public struct Reading: Equatable {
        public var guestFPS = 0.0, presentedFPS = 0.0
        /// Average and worst time between presented frames, in milliseconds.
        public var averageMS = 0.0, worstMS = 0.0
    }
    @Published public private(set) var reading = Reading()

    private var intervals: [Double] = []
    private var last: CFTimeInterval?
    private var windowStart = CACurrentMediaTime()
    private var guestAtStart: UInt64 = 0

    public init() {}

    func presented(at t: CFTimeInterval) {
        if let last { intervals.append((t - last) * 1000) }
        last = t
    }

    func tick(now: CFTimeInterval, guestFrames: UInt64) {
        let dt = now - windowStart
        guard dt >= 0.5 else { return }
        let delta = guestFrames >= guestAtStart ? guestFrames - guestAtStart : guestFrames
        let r = Reading(guestFPS: Double(delta) / dt, presentedFPS: Double(intervals.count) / dt,
                        averageMS: intervals.isEmpty ? 0 : intervals.reduce(0, +) / Double(intervals.count),
                        worstMS: intervals.max() ?? 0)
        if r != reading { reading = r }
        intervals.removeAll(keepingCapacity: true)
        windowStart = now; guestAtStart = guestFrames
    }
}
