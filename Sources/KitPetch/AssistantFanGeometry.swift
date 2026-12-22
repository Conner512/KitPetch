import Foundation

enum FanEdge: Int, CaseIterable {
    case right, left, top, bottom
    var vertical: Bool { self == .right || self == .left }
    var normal: CGPoint {
        switch self {
        case .right: return .init(x: -1, y: 0)
        case .left: return .init(x: 1, y: 0)
        case .top: return .init(x: 0, y: -1)
        case .bottom: return .init(x: 0, y: 1)
        }
    }
    var along: CGPoint { vertical ? .init(x: 0, y: -1) : .init(x: 1, y: 0) }
    static func closest(to p: CGPoint, in f: CGRect) -> FanEdge {
        let gaps = [abs(f.maxX - p.x), abs(f.minX - p.x), abs(f.maxY - p.y), abs(f.minY - p.y)]
        return allCases[gaps.indices.min(by: { gaps[$0] < gaps[$1] })!]
    }
}

extension CGPoint {
    static func + (a: CGPoint, b: CGPoint) -> CGPoint { .init(x: a.x + b.x, y: a.y + b.y) }
    static func - (a: CGPoint, b: CGPoint) -> CGPoint { .init(x: a.x - b.x, y: a.y - b.y) }
    static func * (p: CGPoint, k: CGFloat) -> CGPoint { .init(x: p.x * k, y: p.y * k) }
    func box(_ width: CGFloat, _ height: CGFloat? = nil) -> CGRect {
        .init(x: x - width / 2, y: y - (height ?? width) / 2, width: width, height: height ?? width)
    }
    func mix(_ b: CGPoint, _ t: CGFloat) -> CGPoint { self + (b - self) * t }
    func distance(_ b: CGPoint) -> CGFloat { hypot(b.x - x, b.y - y) }
}

extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

enum Motion {
    static func clamp(_ v: CGFloat) -> CGFloat { min(1, max(0, v)) }
    static func ease(_ raw: CGFloat) -> CGFloat {
        let v = 1 - clamp(raw)
        return 1 - v * v * v
    }
}

enum FanLogic {
    static let resting: CGFloat = 21, openHub: CGFloat = 37
    static let hubPadding: CGFloat = 2
    static let outer: CGFloat = 120, lift: CGFloat = 10
    static let stagger = 0.028, hoverTime = 0.100
    static func duration(_ count: Int, closing: Bool, reduced: Bool = false) -> Double {
        if reduced { return 0.085 }
        return (closing ? 0.126 : 0.152) + stagger * Double(max(0, count - 1))
    }
    static func progress(_ i: Int, time: Double, closing: Bool, reduced: Bool = false) -> CGFloat {
        if reduced {
            let x = Motion.clamp(time / 0.085)
            return closing ? 1 - x : x
        }
        // Delays are deliberately identical in both directions. Only the local curve reverses.
        let x = Motion.clamp((time - Double(i) * stagger) / (closing ? 0.126 : 0.152))
        if x <= 0 { return closing ? 1 : 0 }
        if x >= 1 { return closing ? 0 : 1 }
        if closing { return 1 - x * x * (2 - x) }
        let u = x - 1
        return 1 + 2.04 * u * u * u + 1.04 * u * u
    }
    static func swap(_ i: Int, time: Double, reduced: Bool) -> CGFloat {
        if reduced { return Motion.clamp(time / 0.085) }
        let t = Motion.clamp((time - 0.016 * Double(i)) / 0.122)
        return t * t * (3 - 2 * t)
    }

    static func pageDuration(_ count: Int, reduced: Bool) -> Double {
        reduced ? 0.085 : 0.122 + 0.016 * Double(max(0, count - 1))
    }
}

/// Unflipped AppKit coordinates. An edge changes only the direction of
/// expansion. Neither switching pages nor moving the pointer moves the hub.
struct FanLayout: Equatable {
    let edge: FanEdge?
    let count: Int

    init(edge: FanEdge?, count: Int = AssistantPreferences.home.count) {
        self.edge = edge
        self.count = max(1, count)
    }

    static let circle = FanLayout(edge: nil)
    var isHalf: Bool { edge != nil }
    var halfAngle: CGFloat { (isHalf ? .pi / 2 : .pi) / CGFloat(count) }
    var inner: CGFloat { hub + FanLogic.hubPadding }
    var outer: CGFloat { isHalf ? 150 : FanLogic.outer }
    var hub: CGFloat { isHalf ? 23.5 : FanLogic.openHub }
    var contentRadius: CGFloat { isHalf ? (count == AssistantPreferences.capacity ? 110 : 105) : 81 }

    /// Maximum extent including sector hover, relative to the center.
    var bounds: CGRect {
        let reach = outer + FanLogic.lift
        guard let edge else { return CGPoint.zero.box(2 * reach) }
        let back = ceil(hub * 1.022)
        return (edge.normal * ((reach - back) / 2)).box(
            edge.vertical ? reach + back : 2 * reach,
            edge.vertical ? 2 * reach : reach + back
        )
    }

    // Full circle starts at twelve o'clock and proceeds clockwise. A half
    // circle runs top to bottom on vertical edges, left to right otherwise.
    func direction(_ index: CGFloat) -> CGPoint {
        guard let edge else {
            let angle = index * 2 * halfAngle
            return CGPoint(x: sin(angle), y: cos(angle))
        }
        let angle = (index + 0.5) * 2 * halfAngle - .pi / 2
        return edge.normal * cos(angle) + edge.along * sin(angle)
    }

    func direction(_ i: Int) -> CGPoint { direction(CGFloat(i)) }

    func hit(_ offset: CGPoint, expanded: Int? = nil) -> Int? {
        let d = hypot(offset.x, offset.y)
        guard d >= inner, d <= outer + FanLogic.lift else { return nil }
        let index: Int
        if let edge {
            let depth = offset.x * edge.normal.x + offset.y * edge.normal.y
            guard depth > 0 else { return nil }
            let along = offset.x * edge.along.x + offset.y * edge.along.y
            let position = (atan2(along, depth) + .pi / 2) / (2 * halfAngle)
            index = min(count - 1, max(0, Int(position)))
        } else {
            let angle = atan2(offset.x, offset.y)
            index = (Int(floor(angle / (2 * halfAngle) + 0.5)) + count) % count
        }
        return d <= outer + (expanded == index ? FanLogic.lift : 0) ? index : nil
    }
}

/// Resolve the launcher position once on drop. Opening and closing never
/// recompute it, even if the pointer has moved since the release.
struct FanPlacement {
    static let snapDistance: CGFloat = 52
    static let inset: CGFloat = 30
    let center: CGPoint
    let layout: FanLayout
    let dockedEdge: FanEdge?
    let scale: CGFloat

    var menuBounds: CGRect {
        layout.bounds.applying(CGAffineTransform(scaleX: scale, y: scale))
            .offsetBy(dx: center.x, dy: center.y)
    }

    init(drop: CGPoint, in visible: CGRect, scale requested: CGFloat = 1) {
        let f = visible.standardized
        // A scaled half-circle must fit along the shortest edge, even on
        // compact displays. Keep the original preference for other screens.
        let halfReach = FanLayout(edge: .right).outer + FanLogic.lift + 10
        scale = f.isEmpty ? requested : min(requested, min(f.width, f.height) / (2 * halfReach))
        func clamp(_ value: CGFloat, lower: CGFloat, upper: CGFloat, margin: CGFloat = 0) -> CGFloat {
            let padding = min(margin, (upper - lower) / 2)
            return min(upper - padding, max(lower + padding, value))
        }
        let p = CGPoint(
            x: clamp(drop.x, lower: f.minX, upper: f.maxX),
            y: clamp(drop.y, lower: f.minY, upper: f.maxY))
        let nearest = FanEdge.closest(to: p, in: f)
        let gap = nearest.vertical ? min(p.x - f.minX, f.maxX - p.x) : min(p.y - f.minY, f.maxY - p.y)
        // Leave room for the lifted sector and the short entrance overshoot.
        if gap >= (FanLayout.circle.outer + FanLogic.lift + 10) * scale {
            center = p
            layout = .circle
            dockedEdge = nil
            return
        }
        let inward = FanLayout(edge: nearest)
        let reach = halfReach * scale
        let snap = gap <= Self.snapDistance * scale
        layout = inward
        dockedEdge = snap ? nearest : nil
        // Just outside the snap zone the dot is still free. Only correct
        // the coordinate parallel to the edge if the fan would hit a corner.
        let anchor = snap ? p + nearest.normal * (Self.inset * scale - gap) : p
        if nearest.vertical {
            center = CGPoint(x: anchor.x, y: clamp(anchor.y, lower: f.minY, upper: f.maxY, margin: reach))
        } else {
            center = CGPoint(x: clamp(anchor.x, lower: f.minX, upper: f.maxX, margin: reach), y: anchor.y)
        }
    }
}

// Preserve the exact displayed radii when an in-progress entrance is dismissed.
struct FanFrame {
    let layout: FanLayout
    var amount: [CGFloat]
    var focus: [CGFloat]
    var hub: CGFloat
    var hubHover: CGFloat = 0
    var hubBack: CGFloat = 0
    var pressed: Int?
    var reduced = false

    init(layout: FanLayout = .circle, expanded: Bool = false) {
        self.layout = layout
        hub = expanded ? 1 : 0
        amount = Array(repeating: hub, count: layout.count)
        focus = Array(repeating: 0, count: layout.count)
    }

    static let center = -1
    var hubRadius: CGFloat { FanLogic.resting + (layout.hub - FanLogic.resting) * hub }
    var lensRadius: CGFloat { hubRadius * (pressed == Self.center ? 0.95 : 1 + hubHover * 0.022) }
    func outerRadius(_ index: Int) -> CGFloat {
        guard !reduced else { return layout.outer }
        return layout.outer + focus[index] * FanLogic.lift - (pressed == index ? 3 : 0)
    }
    func visibleRadius(_ index: Int) -> CGFloat {
        let scale = reduced && amount[index] > 0 ? 1 : amount[index]
        return max(lensRadius, outerRadius(index) * scale)
    }
    func sectorOpacity(_ index: Int) -> CGFloat {
        reduced ? amount[index] : Motion.clamp((amount[index] - 0.185) / 0.53)
    }
    mutating func run(from base: FanFrame, time: Double, closing: Bool) {
        for i in amount.indices {
            let p = FanLogic.progress(i, time: time, closing: closing, reduced: reduced)
            amount[i] = closing ? base.amount[i] * p : base.amount[i] + (1 - base.amount[i]) * p
        }

        // Keep the hub in place while the leading sectors retreat. Finish
        // collapsing it with the last sector, even for a single-entry menu.
        let duration = FanLogic.duration(layout.count, closing: true)
        let remaining = duration - time
        let p =
            reduced
            ? Motion.clamp(time / 0.085)
            : Motion.ease(closing ? 1 - remaining / min(0.135, duration) : time / 0.135)
        hub = closing ? base.hub * (1 - p) : base.hub + (1 - base.hub) * p
    }

    mutating func highlight(from base: FanFrame, to index: Int?, time: Double) {
        let p = Motion.ease(time / FanLogic.hoverTime)
        for i in focus.indices { focus[i] = base.focus[i] + ((index == i ? 1 : 0) - base.focus[i]) * p }
        hubHover = base.hubHover + ((index == Self.center ? 1 : 0) - base.hubHover) * p
    }
}
