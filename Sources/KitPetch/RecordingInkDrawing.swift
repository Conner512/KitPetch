import CoreGraphics
import CoreText
import Foundation

enum RecordingInkTool: String, CaseIterable, Sendable {
    case pen, marker, arrow, rectangle, laser, spotlight, magnifier, mosaic, step, ellipse, text, eraser

    var transient: Bool { self == .laser || self == .spotlight || self == .magnifier }
}

/// Diameters in screen points, shared by the cursor and the vector cut.
enum RecordingEraserSize: Int, CaseIterable, Sendable {
    case small = 8, medium = 14, large = 22, extraLarge = 32

    var diameter: CGFloat { CGFloat(rawValue) }

    func sweep(from start: CGPoint, to end: CGPoint) -> CGPath {
        if start == end {
            return CGPath(ellipseIn: CGRect(origin: start, size: .zero)
                .insetBy(dx: -diameter / 2, dy: -diameter / 2), transform: nil)
        }
        let line = CGMutablePath()
        line.move(to: start)
        line.addLine(to: end)
        return line.copy(strokingWithWidth: diameter, lineCap: .round, lineJoin: .round, miterLimit: 2)
    }
}

// Immutable snapshots cross to the writer. Both paths use AppKit points, bottom left
// origin, even when the encoded movie/GIF is smaller than the native screen.
struct RecordingInkMark: Sendable {
    struct Point: Sendable {
        var position: CGPoint
        var time: TimeInterval
    }

    var tool: RecordingInkTool
    var color: CGColor
    var weight: CGFloat
    var lifetime: TimeInterval
    var points: [Point]
    var label = ""
    var ended: TimeInterval?
    var sequence = 0

    // Each gesture saves one vector result per affected mark. Snapshots already
    // queued for the movie keep their old paths, and later marks start uncut.
    // Only immutable copies cross the queue boundary. Cache the bounds as well
    // so a drag past long strokes needn't reconstruct or walk them on each move.
    struct Cut: @unchecked Sendable {
        let sequence: Int
        let remaining: CGPath
        let bounds: CGRect

        init(sequence: Int, remaining: CGPath) {
            self.sequence = sequence
            self.remaining = remaining
            bounds = remaining.boundingBoxOfPath
        }
    }
    private(set) var original: Cut?
    var cuts: [Cut] = []
    var isErased: Bool { cuts.last?.remaining.isEmpty == true }

    var start: CGPoint { points[0].position }
    var end: CGPoint { points.last!.position }
    var width: CGFloat { tool == .marker ? weight * 4.8 : weight }
    var expires: TimeInterval {
        guard let ended else { return .infinity }
        if tool == .laser { return ended + 0.34 }
        return lifetime > 0 && tool != .mosaic ? ended + lifetime : .infinity
    }

    mutating func append(_ point: CGPoint, at time: TimeInterval) {
        let next = Point(position: point, time: time)
        if tool == .laser {
            points.removeAll { time - $0.time > 0.34 }
            points.append(next)
        } else if tool == .marker || tool == .pen {
            if hypot(end.x - point.x, end.y - point.y) >= 0.45 { points.append(next) }
        } else if tool != .step && tool != .text {
            if points.count == 1 { points.append(next) } else { points[1] = next }
        }
    }

    var box: CGRect {
        let rect = CGRect(origin: start, size: CGSize(width: end.x - start.x, height: end.y - start.y)).standardized
        if tool == .mosaic && max(rect.width, rect.height) < 4 {
            return CGRect(x: start.x - 55, y: start.y - 20, width: 110, height: 40)
        }
        return CGRect(x: rect.minX, y: rect.minY, width: max(rect.width, 1), height: max(rect.height, 1))
    }

    private var path: CGPath {
        let path = CGMutablePath()
        switch tool {
        case .rectangle: path.addRect(box)
        case .ellipse: path.addEllipse(in: box)
        case .arrow:
            let dx = end.x - start.x, dy = end.y - start.y
            let angle = atan2(dy, dx), length = min(hypot(dx, dy) * 0.5, 10 + 1.6 * weight)
            path.move(to: start)
            path.addLine(to: end)
            for delta in [-0.5, 0.5] {
                path.move(to: end)
                path.addLine(to: CGPoint(x: end.x - length * cos(angle + delta), y: end.y - length * sin(angle + delta)))
            }
        default:
            path.addLines(between: points.map(\.position))
        }
        if points.count == 1 {
            path.move(to: start)
            path.addLine(to: CGPoint(x: start.x + 0.01, y: start.y))
        }
        return path
    }

    private func outline(in bounds: CGRect) -> CGPath {
        switch tool {
        case .step, .text:
            return badge(in: bounds).outline(round: tool == .step)
        case .mosaic:
            return CGPath(rect: box.intersection(bounds), transform: nil)
        default:
            return path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 2)
        }
    }

    mutating func erase(_ sweep: CGPath, in bounds: CGRect, gesture: Int) {
        if original == nil { original = Cut(sequence: sequence, remaining: outline(in: bounds)) }
        guard let visible = cuts.last ?? original, visible.bounds.intersects(sweep.boundingBoxOfPath),
              !visible.remaining.intersection(sweep).isEmpty else { return }
        let remaining = visible.remaining.subtracting(sweep)
        if cuts.last?.sequence == gesture { cuts.removeLast() }
        cuts.append(Cut(sequence: gesture, remaining: remaining))
    }

    private func badge(in bounds: CGRect) -> InkBadge {
        let numbered = tool == .step
        let size = numbered ? 11 + weight : 13 + 1.8 * weight
        let rgb = color.components ?? []
        let darkText = rgb.count >= 3 && rgb[0] * 0.21 + rgb[1] * 0.72 + rgb[2] * 0.07 > 0.59
        return InkBadge(label: label, size: size, darkText: darkText, anchor: start, bounds: bounds, numbered: numbered)
    }

    func lensSource(in bounds: CGRect) -> CGRect {
        let r = min(72, bounds.width * 0.24, bounds.height * 0.24)
        return CGRect(x: min(bounds.width - r, max(0, end.x - r / 2)),
                      y: min(bounds.height - r, max(0, end.y - r / 2)), width: r, height: r)
    }

    func draw(in context: CGContext, bounds: CGRect, source: CGImage?, now: TimeInterval,
              masks: [CGRect] = [], sample: CGImage? = nil) {
        context.saveGState()
        defer { context.restoreGState() }
        let alpha = min(1, max(0, (expires - now) / 0.34))
        context.setAlpha(alpha * (tool == .marker ? 0.38 : 1))
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setStrokeColor(color)
        context.setFillColor(color)
        if let remaining = cuts.last?.remaining {
            guard !remaining.isEmpty else { return }
            // Cut only the annotation. Clearing pixels on the shared context
            // would punch black holes in the video instead of showing the desktop.
            context.addPath(remaining)
            switch tool {
            case .text, .step, .mosaic: context.clip()
            default:
                context.fillPath()
                return
            }
        }
        switch tool {
        case .text, .step: badge(in: bounds).draw(in: context, fill: color, round: tool == .step)
        case .mosaic:
            // A solid cover is safer than briefly disclosing the marked region
            // while waiting for the first clean source frame.
            let area = box.intersection(bounds)
            guard !area.isEmpty else { return }
            context.setFillColor(gray: 0.25, alpha: 1)
            context.fill(area)
            guard let crop = sample ?? Self.crop(source, rect: area, bounds: bounds),
                  let tile = CGContext(data: nil, width: max(1, Int(area.width / 12)), height: max(1, Int(area.height / 12)),
                                       bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
            tile.interpolationQuality = .high
            tile.draw(crop, in: CGRect(x: 0, y: 0, width: tile.width, height: tile.height))
            if let image = tile.makeImage() {
                context.interpolationQuality = .none
                context.draw(image, in: area)
            }
        case .magnifier:
            let r = min(72, bounds.width * 0.24, bounds.height * 0.24)
            let x = min(max(end.x, r + 2), bounds.width - r - 2)
            let y = min(max(end.y, r + 2), bounds.height - r - 2)
            let lens = CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)
            let area = lensSource(in: bounds)
            // The source frame is clean. Never reveal a pixelated area by
            // magnifying it again at another position.
            if masks.contains(where: { $0.intersects(area.insetBy(dx: -1, dy: -1)) }) {
                context.setFillColor(gray: 0.2, alpha: 1)
                context.fillEllipse(in: lens)
            } else if let crop = sample ?? Self.crop(source, rect: area, bounds: bounds) {
                context.saveGState()
                context.addEllipse(in: lens)
                context.clip()
                context.draw(crop, in: lens)
                context.restoreGState()
            }
            context.setStrokeColor(gray: 0.1, alpha: 0.75)
            context.setLineWidth(5)
            context.strokeEllipse(in: lens)
            context.setStrokeColor(gray: 1, alpha: 1)
            context.setLineWidth(3)
            context.strokeEllipse(in: lens)
        case .spotlight:
            let r = min(42 + weight * 7, bounds.width * 0.25, bounds.height * 0.25)
            if let gradient = CGGradient(colorSpace: CGColorSpaceCreateDeviceGray(),
                                         colorComponents: [0.06, 0, 0.06, 0.68], locations: nil, count: 2) {
                context.drawRadialGradient(gradient, startCenter: end, startRadius: r * 0.84,
                                           endCenter: end, endRadius: r * 1.22, options: .drawsAfterEndLocation)
            }
        case .laser:
            context.setShadow(offset: .zero, blur: 8, color: color)
            for i in points.indices.dropFirst().reversed() {
                let intensity = 1 - (now - points[i].time) / 0.34
                if intensity <= 0 { break }
                context.setAlpha(min(1, intensity))
                context.setLineWidth((weight + 1) * intensity)
                context.strokeLineSegments(between: [points[i - 1].position, points[i].position])
            }
            context.setAlpha(alpha)
            let disk = CGRect(origin: end, size: .zero)
            context.fillEllipse(in: disk.insetBy(dx: -weight - 3, dy: -weight - 3))
            context.setFillColor(gray: 1, alpha: 1)
            context.fillEllipse(in: disk.insetBy(dx: -2, dy: -2))
        case .eraser: break
        default:
            context.setLineWidth(width)
            context.addPath(path)
            context.strokePath()
        }
    }

    // CGImage.cropping uses a top-left pixel origin. Clamp FIRST so a drag
    // beyond the selection cannot sample from an adjacent display or window.
    static func crop(_ source: CGImage?, rect: CGRect, bounds: CGRect) -> CGImage? {
        guard let source, !bounds.isEmpty else { return nil }
        let sx = CGFloat(source.width) / bounds.width, sy = CGFloat(source.height) / bounds.height
        let safe = rect.intersection(bounds)
        guard !safe.isEmpty else { return nil }
        return source.cropping(to: CGRect(x: safe.minX * sx, y: (bounds.height - safe.maxY) * sy,
                                          width: safe.width * sx, height: safe.height * sy).integral)
    }
}

private struct InkBadge {
    let line: CTLine
    let rect: CGRect
    let ascent: CGFloat
    let descent: CGFloat

    init(label: String, size: CGFloat, darkText: Bool, anchor: CGPoint, bounds: CGRect, numbered: Bool) {
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: darkText ? 0.1 : 1, alpha: 1)
        ]
        let full = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attributes))
        let token = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
        line = CTLineCreateTruncatedLine(full, max(1, bounds.width - 20), .end, token) ?? full
        var top: CGFloat = 0, bottom: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &top, &bottom, nil)
        ascent = top
        descent = bottom
        let w = min(bounds.width, max(numbered ? size * 1.8 : 0, ceil(width) + 14))
        let h = min(bounds.height, numbered ? w : ceil(top + bottom) + 10)
        rect = CGRect(x: max(0, min(bounds.width - w, anchor.x - (numbered ? w / 2 : 5))),
                      y: max(0, min(bounds.height - h, anchor.y - h / 2)), width: w, height: h)
    }

    func outline(round: Bool) -> CGPath {
        let corner = round ? rect.height / 2 : 7
        return CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
    }

    func draw(in context: CGContext, fill: CGColor, round: Bool) {
        let path = outline(round: round)
        context.setFillColor(fill)
        context.setShadow(offset: CGSize(width: 0, height: -1), blur: 4, color: CGColor(gray: 0, alpha: 0.3))
        context.addPath(path)
        context.fillPath()
        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.setStrokeColor(gray: 1, alpha: 0.65)
        context.setLineWidth(1)
        context.addPath(path)
        context.strokePath()
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: rect.midX - CTLineGetTypographicBounds(line, nil, nil, nil) / 2,
                                       y: rect.midY + (descent - ascent) / 2)
        CTLineDraw(line, context)
    }
}

struct RecordingInkDrawing: Sendable {
    struct Cue: Sendable {
        var point: CGPoint
        var time: TimeInterval
        var shortcut: String?
        var duration: TimeInterval { shortcut == nil ? 0.59 : 1.25 }
    }

    let bounds: CGRect
    var marks: [RecordingInkMark] = []
    var cues: [Cue] = []
    var time: TimeInterval = 0

    var visible: Bool { !marks.isEmpty || !cues.isEmpty }
    var needsSource: Bool { marks.contains { $0.tool == .magnifier || $0.tool == .mosaic } }

    func draw(in context: CGContext, source: CGImage?, samples: [Int: CGImage] = [:]) {
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: bounds)
        let masks = marks.compactMap { $0.tool == .mosaic ? $0.box : nil }
        for mark in marks {
            mark.draw(in: context, bounds: bounds, source: source, now: time, masks: masks,
                      sample: samples[mark.sequence])
        }
        for cue in cues {
            context.saveGState()
            let age = time - cue.time
            context.setAlpha(max(0, min(1, (cue.duration - age) / 0.18)))
            if let key = cue.shortcut {
                let w = min(bounds.width, CGFloat(key.count) * 18 + 32)
                let bottom = CGPoint(x: (bounds.width - w) / 2 + 5, y: min(bounds.height / 2, 42))
                InkBadge(label: key, size: 19, darkText: false, anchor: bottom, bounds: bounds, numbered: false)
                    .draw(in: context, fill: CGColor(gray: 0.1, alpha: 0.9), round: false)
            } else {
                let r = 8 + 21 * pow(max(0, age / cue.duration), 0.65)
                let ring = CGRect(x: cue.point.x - r, y: cue.point.y - r, width: r * 2, height: r * 2)
                context.setFillColor(red: 1, green: 0.74, blue: 0.16, alpha: 0.22)
                context.fillEllipse(in: ring)
                context.setStrokeColor(gray: 1, alpha: 0.82)
                context.setLineWidth(5)
                context.strokeEllipse(in: ring)
                context.setStrokeColor(red: 1, green: 0.56, blue: 0.04, alpha: 1)
                context.setLineWidth(2.6)
                context.strokeEllipse(in: ring)
            }
            context.restoreGState()
        }
    }
}
