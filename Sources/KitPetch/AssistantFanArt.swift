import AppKit

extension NSColor {
    fileprivate convenience init(rgb: Int, _ alpha: CGFloat = 1) {
        self.init(
            srgbRed: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha)
    }
}

@MainActor private enum Glass {
    static func gradient(_ path: NSBezierPath, _ a: NSColor, _ b: NSColor) {
        NSGradient(starting: a, ending: b)?.draw(in: path, angle: -90)
    }
    static func hairline(_ path: NSBezierPath, _ color: NSColor, _ width: CGFloat = 0.8) {
        color.setStroke()
        path.lineWidth = width
        path.stroke()
    }
    static func shadow(_ alpha: CGFloat, _ radius: CGFloat, _ dy: CGFloat, _ draw: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        let shade = NSShadow()
        shade.shadowColor = NSColor(rgb: 0x08142A, alpha)
        shade.shadowBlurRadius = radius
        shade.shadowOffset = CGSize(width: 0, height: dy)
        shade.set()
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        draw()
        ctx.endTransparencyLayer()
        NSGraphicsContext.restoreGraphicsState()
    }
    static func text(
        _ value: String, at point: CGPoint, size: CGFloat, weight: NSFont.Weight,
        color: NSColor
    ) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color,
        ]
        let s = value.size(withAttributes: attrs)
        value.draw(at: CGPoint(x: point.x - s.width / 2, y: point.y - s.height / 2), withAttributes: attrs)
    }
}

@MainActor enum FanArt {
    private static var ctx: CGContext { NSGraphicsContext.current!.cgContext }
    // Keep artwork in the original design coordinates, including during animation.
    static func draw(in bounds: CGRect, scale: CGFloat, content: () -> Void) {
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        c.saveGState()
        defer { c.restoreGState() }
        c.clear(bounds)
        c.translateBy(x: bounds.midX, y: bounds.midY)
        c.scaleBy(x: scale, y: scale)
        content()
    }

    static func mix(_ a: NSColor, _ b: NSColor, _ t: CGFloat) -> NSColor {
        a.blended(withFraction: Motion.clamp(t), of: b) ?? a
    }
    static func opacity(_ value: CGFloat, draw: () -> Void) {
        guard value > 0.001 else { return }
        if value >= 0.999 {
            draw()
            return
        }
        let c = ctx
        c.saveGState()
        c.setAlpha(value)
        c.beginTransparencyLayer(auxiliaryInfo: nil)
        draw()
        c.endTransparencyLayer()
        c.restoreGState()
    }
    // Follow the animated radii in angular order. A rounded transition
    // joins unlike neighbours. At rest the arcs form one uninterrupted circle.
    static func outline(_ s: FanFrame) -> CGPath {
        let layout = s.layout
        let hub = s.lensRadius
        let ccw = layout.edge == .right || layout.edge == .top
        var radii = s.amount.indices.map(s.visibleRadius)
        if !ccw { radii.reverse() }
        if layout.isHalf { radii.append(hub) }
        if let r = radii.first, radii.allSatisfy({ $0 == r }) {
            return CGPath(ellipseIn: CGPoint.zero.box(2 * r), transform: nil)
        }

        let firstAxis = layout.direction(ccw ? 0 : layout.count - 1)
        var angle = atan2(firstAxis.y, firstAxis.x) - layout.halfAngle
        let path = CGMutablePath()
        // Trim both arcs at a step and intersect their tangents with the
        // shared radius. The short transition on hover has no straight edge.
        func trim(_ i: Int, against other: Int) -> CGFloat {
            let arc = i == layout.count ? CGFloat.pi : 2 * layout.halfAngle
            let reach = min(25, sqrt(21 * abs(radii[i] - radii[other])))
            return min(0.36 * arc, atan(reach / radii[i]))
        }
        for i in radii.indices {
            let prev = (i + radii.count - 1) % radii.count
            let next = (i + 1) % radii.count
            let start = angle + trim(i, against: prev)
            angle += i == layout.count ? .pi : 2 * layout.halfAngle
            let a = trim(i, against: next)
            let b = trim(next, against: i)
            path.addArc(center: .zero, radius: radii[i], startAngle: start, endAngle: angle - a, clockwise: false)
            guard a > 0 else { continue }
            let radial = CGPoint(x: cos(angle), y: sin(angle))
            let r1 = radii[i] / cos(a)
            let r2 = radii[next] / cos(b)
            let end = CGPoint(x: cos(angle + b), y: sin(angle + b)) * radii[next]
            let distance = abs(r2 - r1)
            if distance < 50 {
                // A shallow lift should flow over its neighbours, with a
                // shared tangent through the midpoint instead of a notch.
                let t = 0.45 + 0.55 * distance / 50
                let left = path.currentPoint.mix(radial * r1, t)
                let right = end.mix(radial * r2, t)
                path.addQuadCurve(to: (left + right) * 0.5, control: left)
                path.addQuadCurve(to: end, control: right)
            } else {
                let turn: CGFloat = r1 < r2 ? 25 : -25
                path.addQuadCurve(to: radial * (r1 + turn), control: radial * r1)
                path.addLine(to: radial * (r2 - turn))
                path.addQuadCurve(to: end, control: radial * r2)
            }
        }
        path.closeSubpath()
        return path
    }

    // Only the middle of a shared radius is marked. Keep the two endpoints
    // clear of the outline and the hub, even when a neighbour is still moving.
    private static func separators(_ s: FanFrame, dark: Bool, contrast: Bool) {
        let visible = s.amount.indices.map(s.sectorOpacity)
        guard let strength = visible.max(), strength > 0 else { return }
        let color = dark ? NSColor.white : NSColor(rgb: 0x253449)
        let peak: CGFloat = contrast ? 0.64 : (dark ? 0.145 : 0.11)
        let c = ctx
        c.saveGState()
        defer { c.restoreGState() }
        c.addPath(outline(s))
        c.clip()
        let gradient = NSGradient(colors: [0, peak, peak, 0].map { color.withAlphaComponent($0) })!
        let layout = s.layout
        let count = layout.isHalf || layout.count == 1 ? layout.count - 1 : layout.count
        for i in 0..<count {
            let j = (i + 1) % layout.count
            let near = s.layout.inner + (s.layout.isHalf ? 23.5 : 16)
            let far = min(s.visibleRadius(i), s.visibleRadius(j)) - (s.layout.isHalf ? 18 : 14)
            guard far > near else { continue }
            let direction = layout.direction(CGFloat(i) + 0.5)
            c.saveGState()
            c.setAlpha(min(visible[i], visible[j]))
            c.move(to: direction * near)
            c.addLine(to: direction * far)
            c.setLineWidth(contrast ? 1.25 : 0.7)
            c.replacePathWithStrokedPath()
            c.clip()
            gradient.draw(from: direction * near, to: direction * far, options: [])
            c.restoreGState()
        }
        let ring = NSBezierPath(ovalIn: CGPoint.zero.box(2 * (s.lensRadius - 2)))
        Glass.hairline(
            ring, color.withAlphaComponent(peak * strength * (contrast ? 0.78 : 0.65)), contrast ? 1.25 : 0.7)
    }

    static func drawElevation(_ s: FanFrame, at point: CGPoint, dark: Bool) {
        let opacity = s.amount.indices.map(s.sectorOpacity).max() ?? 0
        guard opacity > 0.001 else { return }
        let path = outline(s)
        let box = path.boundingBoxOfPath.integral.insetBy(dx: -46, dy: -46)
        guard let rim = FeatherMask.rasterize(path, in: box, sigma: s.feather)?.makeImage(),
            let ambient = FeatherMask.rasterize(path, in: box, sigma: 15)?.makeImage()
        else { return }
        let c = ctx
        c.saveGState()
        c.translateBy(x: point.x, y: point.y)
        c.setAlpha(opacity)
        c.beginTransparencyLayer(auxiliaryInfo: nil)
        func paint(_ mask: CGImage, down: CGFloat, alpha: CGFloat) {
            let area = box.offsetBy(dx: 0, dy: -down)
            c.saveGState()
            c.clip(to: area, mask: mask)
            c.setFillColor(NSColor(rgb: dark ? 0x020610 : 0x111E35, alpha).cgColor)
            c.fill(area)
            c.restoreGState()
        }
        paint(ambient, down: 11, alpha: dark ? 0.36 : 0.22)
        paint(rim, down: 2, alpha: dark ? 0.15 : 0.09)
        // Ease into the same edge as the glass. A hard knockout here would
        // draw a sharp circle even if the native backdrop is fully feathered.
        c.setBlendMode(.destinationOut)
        paint(rim, down: 0, alpha: 1)
        c.endTransparencyLayer()
        c.restoreGState()
    }
    // Match ClipboardGlass.needsSolidBackground in the main app. In regular
    // mode the system is the sole source of the material, including on hover.
    static var requiresSolid: Bool {
        let workspace = NSWorkspace.shared
        return workspace.accessibilityDisplayShouldReduceTransparency
            || workspace.accessibilityDisplayShouldIncreaseContrast
    }
    static func ink(_ dark: Bool) -> NSColor { NSColor(rgb: dark ? 0xF7F8FC : 0x17191F) }
    static func active(_ dark: Bool) -> NSColor { NSColor(rgb: dark ? 0x93D1FF : 0x005DC5) }
    static func accessiblePlate(_ path: NSBezierPath, dark: Bool) {
        let c = ctx
        c.saveGState()
        path.addClip()
        NSColor(rgb: dark ? 0x242832 : 0xF5F7FE).setFill()
        path.fill()
        Glass.hairline(path, NSColor(rgb: dark ? 0xC3CDDC : 0x535F71), 2)
        c.restoreGState()
    }

    // Reuse the vector image shown in the menu bar, tinting its template at
    // the size of the hub while leaving the center of the photo transparent.
    private static let brand = KitPetchBrand.statusIcon(paused: false)
    private static func drawBrand(size: CGFloat, dark: Bool) {
        let c = ctx
        let rect = CGPoint.zero.box(size)
        c.saveGState()
        c.beginTransparencyLayer(auxiliaryInfo: nil)
        brand.draw(in: rect)
        c.setBlendMode(.sourceIn)
        c.setFillColor(NSColor(rgb: dark ? 0xDFE6F0 : 0x394659).cgColor)
        c.fill(rect)
        c.endTransparencyLayer()
        c.restoreGState()
    }

    private static func pearl(at p: CGPoint, radius: CGFloat, hover: CGFloat, dark: Bool) {
        // Use a broad tonal falloff instead of an opaque outer stroke. The
        // same pearl remains visible during the first frames of expansion.
        let c = ctx
        let shade = dark ? 0x070F1F : 0x273751
        let strength: CGFloat = dark ? 0.19 : 0.115
        let colors = [
            NSColor(rgb: shade, 0), NSColor(rgb: shade, strength * 0.44),
            NSColor(rgb: shade, strength + 0.025 * hover), NSColor(rgb: shade, 0),
        ]
        if let halo = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                 colors: colors.map { $0.cgColor } as CFArray,
                                 locations: [0, 0.42, 0.65, 1]) {
            let center = p + CGPoint(x: 0, y: -radius * 0.045)
            c.drawRadialGradient(halo, startCenter: center, startRadius: radius * 0.4,
                                 endCenter: center, endRadius: radius * 1.14, options: [])
        }
        let disk = NSBezierPath(ovalIn: p.box(radius * (0.93 + hover * 0.07)))
        let bright = dark ? NSColor(rgb: 0xF2F6FF, 0.88) : NSColor.white
        let base = NSColor(rgb: dark ? 0xBCC7D8 : 0xE4EBF5, 0.80 + 0.15 * hover)
        Glass.shadow(0.13 + hover * 0.04, 3.5, -1) {
            Glass.gradient(disk, bright, base)
        }
    }

    // System glass is composited separately. Without alpha in the panel's
    // own backing store, clicks in gaps between glyphs can reach other apps.
    // Paint only the live silhouette, leaving the unused half transparent.
    static func cover(_ path: CGPath) {
        let c = ctx
        c.saveGState()
        c.setFillColor(NSColor.windowBackgroundColor.withAlphaComponent(0.02).cgColor)
        c.addPath(path)
        c.fillPath()
        c.restoreGState()
    }

    static func launcher(at p: CGPoint, radius: CGFloat, hover: CGFloat, pressed: Bool, dark: Bool) {
        let r = radius * (pressed ? 0.95 : 1 + hover * 0.022)
        cover(CGPath(ellipseIn: p.box(r * 2), transform: nil))
        if requiresSolid { accessiblePlate(NSBezierPath(ovalIn: p.box(r * 2)), dark: dark) }
        pearl(at: p, radius: r, hover: hover, dark: dark)
    }
    private static func symbol(_ name: String, at p: CGPoint, size: CGFloat, color: NSColor) {
        let weight: NSFont.Weight =
            NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? .medium : .regular
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard
            let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(
                config)
        else { return }
        image.draw(in: p.box(image.size.width, image.size.height))
    }

    private static func glyph(
        _ action: AssistantAction, at p: CGPoint, zoom: CGFloat,
        layout: FanLayout, dark: Bool, focus: CGFloat
    ) {
        let c = ctx
        c.saveGState()
        defer { c.restoreGState() }
        c.translateBy(x: p.x, y: p.y)
        c.scaleBy(x: zoom, y: zoom)
        let compact = layout.isHalf && layout.count == AssistantPreferences.capacity
        let iconSize: CGFloat = compact ? 17.5 : (layout.isHalf ? 19 : 20.5)
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let color = highContrast ? ink(dark) : mix(ink(dark), active(dark), focus)
        symbol(
            action.icon, at: CGPoint(x: 0, y: compact ? 8 : 9.5),
            size: action == .more ? iconSize * 0.90 : iconSize, color: color)
        let long = action.title.count > 4
        let size: CGFloat =
            compact
            ? (long ? 9 : 10.6)
            : layout.isHalf ? (long ? 10.1 : 11.5) : (long ? 11.0 : 12.1)
        Glass.text(
            action.title, at: CGPoint(x: 0, y: compact ? -10 : (layout.isHalf ? -12 : -13.5)),
            size: size, weight: highContrast ? .semibold : (focus > 0.5 ? .medium : .regular),
            color: color)
    }

    // Draw the previous and next pages against their own angular divisions.
    // The shell never reopens, even when a one-item level replaces six.
    private static func items(
        _ actions: [AssistantAction], frame: FanFrame, dark: Bool,
        transition: FanPageChange?, outgoing: Bool
    ) {
        let layout = frame.layout
        for i in actions.indices where frame.amount[i] > 0.04 {
            let h = frame.focus[i]
            let press = frame.pressed == i && !frame.reduced
            let extent: CGFloat = frame.reduced ? 0 : h
            let z: CGFloat = frame.reduced ? 1 : frame.amount[i]
            let normal = layout.direction(i)
            let inset: CGFloat = !layout.isHalf && abs(normal.y) > 0.7 ? 4.5 : 0
            let at = normal * (layout.contentRadius - inset + extent * 4.8 - (press ? 1.5 : 0))
            // Keep symbols behind the lens until they have cleared its rim.
            let appear = Motion.clamp((at.distance(.zero) * z - frame.hubRadius - 2) / 17)
            let progress = transition?.progress(i) ?? 1
            let offset = outgoing ? progress : 1 - progress
            let alpha = frame.sectorOpacity(i) * appear * (1 - Motion.clamp(offset * 1.85))
            guard alpha > 0.001 else { continue }
            let sign: CGFloat = (transition?.forward == true) == outgoing ? 1 : -1
            let slide = frame.reduced ? CGPoint.zero : normal * (8 * offset * sign)
            let zoom: CGFloat = (press ? 0.97 : 1) + extent * 0.048
            opacity(alpha) {
                glyph(
                    actions[i], at: (at + slide) * z, zoom: zoom * z,
                    layout: layout, dark: dark, focus: h)
            }
        }
    }

    static func draw(_ s: FanFrame, actions: [AssistantAction], transition: FanPageChange?, dark: Bool) {
        cover(outline(s))
        if requiresSolid { accessiblePlate(NSBezierPath(cgPath: outline(s)), dark: dark) }
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        var fade: CGFloat = 1
        if let transition {
            if transition.from.layout != s.layout {
                fade = Motion.clamp(transition.elapsed / transition.duration)
                opacity(1 - fade) { separators(transition.from, dark: dark, contrast: contrast) }
            }
            items(
                transition.previous, frame: transition.from, dark: dark,
                transition: transition, outgoing: true)
        }
        opacity(fade) { separators(s, dark: dark, contrast: contrast) }
        items(actions, frame: s, dark: dark, transition: transition, outgoing: false)

        let r = s.lensRadius
        let shown = Motion.clamp(s.hub)
        opacity(Motion.clamp(1 - shown / 0.47)) { pearl(at: .zero, radius: r, hover: s.hubHover, dark: dark) }
        let logo = Motion.clamp((shown - 0.47) / 0.53)
        let home = logo * (1 - s.hubBack)
        opacity(home) {
            drawBrand(size: s.hubRadius * (s.layout.isHalf ? 0.81 : 0.63), dark: dark)
        }
        opacity(logo * s.hubBack) {
            symbol("chevron.left", at: CGPoint(x: -1, y: 0), size: 18, color: ink(dark))
        }
    }
}
