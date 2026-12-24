import CoreGraphics
import Foundation

/// A deformable strip in AppKit screen coordinates. Both directions use the
/// same path, including when a new flight picks up an interrupted one.
struct PinLiquidMotion {
    let horizontal: Bool
    let duration: TimeInterval
    private let frame: CGRect
    private let destination: CGPoint
    private let bounds: CGRect
    private let start: CGFloat
    private let restoring: Bool
    private let sign: CGFloat
    private let strength: CGFloat
    private let arc: CGFloat

    init(frame: CGRect, destination: CGPoint, menu: Bool, restoring: Bool,
         initialProgress: CGFloat? = nil, screenBounds: CGRect? = nil) {
        self.frame = frame
        self.destination = destination
        self.restoring = restoring
        start = Self.clamp(initialProgress ?? (restoring ? 1 : 0))
        let remaining = restoring ? start : 1 - start
        duration = (restoring ? 0.40 : 0.36) * sqrt(remaining)

        // Choose the edge the ray from the centre would actually hit first.
        let x = (destination.x - frame.midX) / max(frame.width, 1)
        let y = (destination.y - frame.midY) / max(frame.height, 1)
        horizontal = abs(x) >= abs(y)
        let distance = horizontal ? x : y
        sign = distance < 0 ? -1 : 1
        strength = Self.smooth((abs(distance) - 0.39) / 0.70)

        let extent = frame.union(CGRect(origin: destination, size: .zero))
        let envelope = extent.insetBy(dx: -64, dy: -64)
        // Never constrain a flight spanning displays to just one display.
        if let screenBounds, screenBounds.contains(extent) {
            bounds = envelope.intersection(screenBounds)
        } else {
            bounds = envelope
        }
        if horizontal {
            arc = min(menu ? 23 : 47, (bounds.maxY - frame.maxY) * 0.55) * strength
        } else {
            let right = bounds.maxX - frame.maxX
            let left = frame.minX - bounds.minX
            arc = (right >= left ? 1 : -1) * min(31, max(left, right) * 0.55) * strength
        }
    }

    private static func clamp(_ t: CGFloat) -> CGFloat { min(1, max(0, t)) }

    private static func smooth(_ t: CGFloat) -> CGFloat {
        let u = clamp(t)
        return u * u * (3 - 2 * u)
    }

    /// Invert the timing curve on x once per frame, never per vertex.
    private func eased(_ t: CGFloat) -> CGFloat {
        guard t > 0, t < 1 else { return Self.clamp(t) }
        func cubic(_ p1: CGFloat, _ p2: CGFloat, _ u: CGFloat) -> CGFloat {
            let v = 1 - u
            return 3 * v * u * (v * p1 + u * p2) + u * u * u
        }
        var lo: CGFloat = 0
        var hi: CGFloat = 1
        for _ in 0..<18 {
            let u = (lo + hi) / 2
            let x = restoring ? cubic(0.24, 0.25, u) : cubic(0.405, 0.49, u)
            if x < t { lo = u } else { hi = u }
        }
        let u = (lo + hi) / 2
        return restoring ? cubic(0.04, 1, u) : cubic(0.025, 0.975, u)
    }

    // A slight press on collapse and a single overshoot on return. Key these
    // to progress so the other direction can reconstruct the interrupted pose.
    private func spring(at p: CGFloat, returning: Bool) -> CGFloat {
        if !returning {
            return -0.012 * Self.smooth(p / 0.012) * (1 - Self.smooth((p - 0.012) / 0.065))
        }
        let expand = Self.smooth((p - 0.0009) / 0.0051) * (1 - Self.smooth((p - 0.006) / 0.032))
        let settle = Self.smooth(p / 0.0009) * (1 - Self.smooth((p - 0.0009) / 0.002))
        return 0.018 * expand - 0.004 * settle
    }

    func sample(_ fraction: CGFloat) -> Sample {
        let t = Self.clamp(fraction)
        // Travel completes at 86.5% of a return. A small linear component
        // keeps progress distinct throughout the remaining spring frames.
        let progress: CGFloat
        if restoring {
            progress = start * (0.99 * (1 - eased(t / 0.865)) + 0.01 * (1 - t))
        } else {
            progress = start + (1 - start) * eased(t)
        }
        let travel = progress * Self.smooth((progress - 0.00135) / 0.020)
        var pulse = spring(at: progress, returning: restoring)
        if start > 0 && start < 1 {
            let previous = spring(at: progress, returning: !restoring)
            pulse = previous + (pulse - previous) * Self.smooth(t / 0.18)
        }
        let scale = min(1, 780 / max(1, frame.width, frame.height))
        return Sample(progress: progress, opacity: 1 - Self.smooth((progress - 0.92) / 0.08),
                      motion: self, travel: travel, spring: pulse * scale,
                      bend: 4 * travel * (1 - travel) * strength)
    }

    struct Sample {
        let progress: CGFloat
        let opacity: CGFloat
        fileprivate let motion: PinLiquidMotion
        fileprivate let travel: CGFloat
        fileprivate let spring: CGFloat
        fileprivate let bend: CGFloat

        /// UV runs from the bottom left to the top right of the original pin.
        func point(_ uv: CGPoint) -> CGPoint {
            let rect = motion.frame
            if progress <= 0 {
                return CGPoint(x: rect.minX + uv.x * rect.width, y: rect.minY + uv.y * rect.height)
            }
            if progress >= 1 { return motion.destination }
            let horizontal = motion.horizontal
            let u = (horizontal ? uv.x : uv.y) - 0.5
            let v = (horizontal ? uv.y : uv.x) - 0.5
            let f = 0.5 + u * motion.sign
            // The leading edge travels first. Cross-sections stay ordered even
            // at close range, where bend falls off to a uniform scale.
            let a = travel + 0.234 * (f - 0.5) * bend
            let neck = 0.17 + 1.015 * (1 - PinLiquidMotion.smooth((f - 0.025) / 0.835))
                + 0.12 * PinLiquidMotion.smooth((f - 0.86) / 0.14)
            let scale = (1 - a) * (1 + spring)
            let width = horizontal ? rect.width : rect.height
            let height = horizontal ? rect.height : rect.width
            let along = (horizontal ? rect.midX : rect.midY) * (1 - a)
                + (horizontal ? motion.destination.x : motion.destination.y) * a
            let across = (horizontal ? rect.midY : rect.midX) * (1 - a)
                + (horizontal ? motion.destination.y : motion.destination.x) * a
                + 4 * a * (1 - a) * motion.arc
            let bounds = motion.bounds
            let lower = horizontal ? bounds.minY : bounds.minX
            let upper = horizontal ? bounds.maxY : bounds.maxX
            let span = min(upper - lower, height * scale * (1 + (neck - 1) * bend))
            let side = min(upper - span / 2, max(lower + span / 2, across)) + v * span
            let axis = along + u * width * scale
            if horizontal {
                return CGPoint(x: min(bounds.maxX, max(bounds.minX, axis)), y: side)
            }
            return CGPoint(x: side, y: min(bounds.maxY, max(bounds.minY, axis)))
        }
    }
}
