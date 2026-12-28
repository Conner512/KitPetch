import AppKit

enum RecordingPlacement: String, CaseIterable {
    case automatic, fixed, menu

    var title: String {
        switch self {
        case .automatic: "系统自动判定"
        case .fixed: "固定显示"
        case .menu: "菜单栏显示"
        }
    }

    var hint: String {
        switch self {
        case .automatic: "优先固定在录制区域外。全屏或空间不足时，点菜单栏的录制计时器展开控件。"
        case .fixed: "控件始终显示。选区外空间不足时，控件悬浮在屏幕上方，可拖动调整。"
        case .menu: "点菜单栏的录制计时器展开控件。鼠标离开控件 5 秒后自动收起。"
        }
    }
}

/// All frames use AppKit screen points, including on displays left of or below the primary.
struct RecordingLayout {
    enum Host: Equatable { case menu, pinned, floating }
    struct Anchor {
        let host: Host
        let frame: CGRect
        var draggable: Bool { host != .pinned }
    }
    struct Stack {
        let main: CGRect
        let tools: CGRect
        let detail: CGRect
        let above: Bool
    }

    let display: ShelfGeometry
    let visible: CGRect
    let selection: CGRect

    var safe: CGRect {
        let top = min(visible.maxY, display.screen.maxY - display.menuHeight)
        return CGRect(x: visible.minX, y: visible.minY, width: visible.width,
                      height: top - visible.minY).insetBy(dx: 8, dy: 8)
    }

    /// A separate, clickable panel. Reserve the folded player's widest passive state
    /// so a track change cannot displace or cover the recording button.
    func capsule(size: CGSize, shelfVisible: Bool) -> CGRect {
        let frame = display.screen
        let band = display.menuHeight
        let other = display.frame(display.size(.folded, playing: shelfVisible, count: 0))
        let x = (shelfVisible || display.hasNotch) ? other.minX - 12 - size.width : frame.midX - size.width / 2
        let h = min(band, size.height)
        return CGRect(x: max(frame.minX + 4, x.rounded()), y: frame.maxY - floor((band + h) / 2),
                      width: size.width, height: h)
    }

    // A neighbouring indicator is always a round pill. A physical cutout
    // affects its position, never the width of its text or the corner shape.
    func presentationPose(contentWidth: CGFloat, hovering: Bool) -> ShelfPose {
        let pill = ShelfGeometry(screen: display.screen, menuHeight: display.menuHeight)
        var pose = pill.pose(.folded, playing: false, count: 0, hovering: hovering)
        let idle = pill.size(.folded, playing: false, count: 0)
        pose.size.width += max(0, ceil(contentWidth / 2) * 2 - idle.width)
        return pose
    }

    func presentationFrame(size: CGSize, centerX: CGFloat) -> CGRect {
        CGRect(x: max(display.screen.minX + 4, floor(centerX - size.width / 2)),
               y: display.screen.maxY - size.height, width: size.width, height: size.height)
    }

    private func clamp(_ rect: CGRect) -> CGRect {
        let x = max(safe.minX, min(rect.minX, safe.maxX - rect.width))
        let y = max(safe.minY, min(rect.minY, safe.maxY - rect.height))
        return CGRect(origin: CGPoint(x: x, y: y), size: rect.size)
    }

    func anchor(mode: RecordingPlacement, fixed: CGSize, menu: CGSize,
                tools: CGSize = .zero, reserve: CGSize = .zero) -> Anchor {
        let full = selection.insetBy(dx: -0.5, dy: -0.5).contains(display.screen)
        if mode != .menu && !full {
            let x = (selection.midX - fixed.width / 2).rounded()
            let y = (selection.midY - fixed.height / 2).rounded()
            let candidates = [
                CGPoint(x: x, y: selection.minY - fixed.height - 16),
                CGPoint(x: x, y: selection.maxY + 16),
                CGPoint(x: selection.maxX + 16, y: y),
                CGPoint(x: selection.minX - fixed.width - 16, y: y)
            ]
            // Prefer the usual lower edge on ties, but choose another exterior
            // edge if it also fits the complete annotation stack outside.
            var first: Anchor?
            for (index, point) in candidates.enumerated() {
                let frame = clamp(CGRect(origin: point, size: fixed))
                if safe.contains(frame), (index < 2 ? frame.minY == point.y : frame.minX == point.x) {
                    let candidate = Anchor(host: .pinned, frame: frame)
                    if first == nil { first = candidate }
                    if tools == .zero { return candidate }
                    let group = stack(at: frame, tools: tools, detail: reserve, reserve: reserve,
                                      annotating: true, previous: nil)
                    if group.main == frame, !group.tools.intersects(selection),
                       !group.detail.intersects(selection) { return candidate }
                }
            }
            if let first { return first }
        }
        let floating = mode == .fixed
        let size = floating ? fixed : menu
        let top = CGRect(x: (display.screen.midX - size.width / 2).rounded(),
                         y: safe.maxY - size.height, width: size.width, height: size.height)
        return Anchor(host: floating ? .floating : .menu, frame: clamp(top))
    }

    /// Always reserve the larger submenu when annotation opens. Switching from
    /// colour to More must never move the pen under the pointer or split the stack.
    func stack(at frame: CGRect, tools: CGSize, detail: CGSize, reserve: CGSize,
               annotating: Bool, previous: Bool?) -> Stack {
        let edge: CGFloat = 9, gap: CGFloat = 8
        let extent = edge + tools.height + gap + reserve.height
        var main = clamp(frame)
        let width = max(tools.width, reserve.width)
        let center = max(safe.minX + width / 2, min(safe.maxX - width / 2, main.midX))
        let up = safe.maxY - main.maxY, down = main.minY - safe.minY
        let above: Bool
        if up >= extent && down >= extent {
            func overlap(_ y: CGFloat) -> CGFloat {
                let rect = CGRect(x: center - width / 2, y: y, width: width, height: extent - edge)
                let part = rect.intersection(selection)
                return part.isEmpty ? 0 : part.width * part.height
            }
            let difference = overlap(main.minY - extent) - overlap(main.maxY + edge)
            if abs(difference) > width * 8 { above = difference > 0 }
            else { above = previous ?? (up > down) }
        } else if up >= extent || down >= extent {
            above = up >= extent
        } else if let previous, abs(up - down) < 18 {
            above = previous
        } else {
            above = up > down
        }
        if annotating {
            let missing = max(0, extent - (above ? up : down))
            main = clamp(main.offsetBy(dx: 0, dy: above ? -missing : missing))
        }
        func next(_ size: CGSize, after rect: CGRect, space: CGFloat) -> CGRect {
            CGRect(x: center - size.width / 2, y: above ? rect.maxY + space : rect.minY - space - size.height,
                   width: size.width, height: size.height)
        }
        let pens = next(tools, after: main, space: edge)
        return Stack(main: main, tools: pens, detail: next(detail, after: pens, space: gap), above: above)
    }
}

struct RecordingFoldDeadline {
    private(set) var leftAt: TimeInterval?
    mutating func shouldFold(at time: TimeInterval, occupied: Bool) -> Bool {
        if occupied { leftAt = nil; return false }
        guard let leftAt else { self.leftAt = time; return false }
        return time - leftAt >= 5
    }
}
