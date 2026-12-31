import AppKit
import Accelerate

enum EditorTool: String, CaseIterable {
    case select = "选择", rect = "矩形", filledRect = "实心矩形", ellipse = "椭圆"
    case line = "直线", arrow = "箭头", text = "文字", mask = "遮盖"
    case number = "编号", pen = "画笔", crop = "裁剪", magnifier = "局部放大"
    case highlighter = "荧光笔", highlight = "区域高亮"

    var symbol: String {
        switch self {
        case .select: "cursorarrow"
        case .rect: "rectangle"
        case .filledRect: "rectangle.fill"
        case .ellipse: "circle"
        case .line: "line.diagonal"
        case .arrow: "arrow.up.right"
        // The named Latin glyph stays a T in every locale.
        case .text: "t.square"
        case .mask: "square.grid.3x3.fill"
        case .number: "1.circle.fill"
        case .pen: "pencil.tip"
        case .highlighter: "highlighter"
        case .highlight: "inset.filled.rectangle"
        case .crop: "crop"
        case .magnifier: "plus.magnifyingglass"
        }
    }
}

enum EditorInk: String, CaseIterable {
    case red = "红色", orange = "橙色", green = "绿色", blue = "蓝色", purple = "紫色", black = "黑色", white = "白色"
    case yellow = "黄色"

    static let standard: [EditorInk] = [.red, .orange, .green, .blue, .purple, .black, .white]

    var color: NSColor {
        let rgb: Int
        switch self {
        case .red: rgb = 0xED4139
        case .orange: rgb = 0xFF962C
        case .yellow: rgb = 0xFFDC00
        case .green: rgb = 0x2BA66F
        case .blue: rgb = 0x1978EC
        case .purple: rgb = 0x975CE5
        case .black: rgb = 0x000000
        case .white: rgb = 0xFFFFFF
        }
        return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}

/// Measurements are in source pixels so the live border, hit area and
/// flattened output scale with the font, independently of viewport zoom.
struct EditorTextBorder {
    let fontSize: CGFloat
    var padding: CGSize { CGSize(width: fontSize * 0.35, height: fontSize * 0.18) }

    func box(around label: CGRect) -> CGRect {
        label.insetBy(dx: -padding.width, dy: -padding.height)
    }

    func draw(around label: CGRect, ink: EditorInk, in ctx: CGContext) {
        let width = max(1, fontSize * 0.075)
        let radius = fontSize * 0.24
        let rect = box(around: label).insetBy(dx: width / 2, dy: width / 2)
        ctx.saveGState()
        ctx.setStrokeColor(ink.color.cgColor)
        ctx.setLineWidth(width)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.strokePath()
        ctx.restoreGState()
    }
}

/// All geometry uses original image pixels, with the origin at bottom left.
/// Only the image reader (CGImage.cropping) uses top-left coordinates.
struct EditorMark: Identifiable, Equatable {
    enum Kind: Equatable {
        case rect, filledRect, ellipse, line, arrow, solid, mosaic, blur
        case highlighter([CGPoint]), highlight
        case text(String), number(Int), pen([CGPoint]), image(EditorPhoto), magnifier(EditorMagnifier)
    }

    let id = UUID()
    var kind: Kind { didSet { wrappedText = nil } }
    var a: CGPoint
    var b: CGPoint
    var ink: EditorInk
    var weight: CGFloat
    var textBorder = false
    // Source-pixel content area, excluding the independent border padding.
    // New text follows the ink until the user drags an edge.
    var textBox: CGSize?
    // Keep automatic line breaks out of the editable string. Removing a
    // border or shrinking the font can give the original text room again.
    var wrappedText: String?
    // Preserve the previous crop when a later insertion extends the canvas.
    var clip: CGRect?
    // A redaction deliberately placed over a callout in the padding
    // survives later photo joins or deletion of the callout.
    var masksMargin = false
    var highlightStyle: EditorHighlightStyle = .spotlight
    var highlightOpacity: CGFloat = 0.45

    var photo: EditorPhoto? {
        if case .image(let photo) = kind { return photo }
        return nil
    }

    mutating func setFrame(_ rect: CGRect) {
        if let clip, !bounds.isEmpty {
            let old = bounds
            let x = rect.width / old.width, y = rect.height / old.height
            self.clip = CGRect(x: rect.minX + (clip.minX - old.minX) * x,
                               y: rect.minY + (clip.minY - old.minY) * y,
                               width: clip.width * x, height: clip.height * y)
        }
        a = rect.origin
        b = CGPoint(x: rect.maxX, y: rect.maxY)
    }

    var label: NSAttributedString? {
        guard case .text(let value) = kind else { return nil }
        return NSAttributedString(string: wrappedText ?? value, attributes: [
            .foregroundColor: ink.color,
            .font: NSFont.systemFont(ofSize: weight, weight: .semibold)
        ])
    }

    var borderStyle: EditorTextBorder? {
        guard textBorder, case .text = kind else { return nil }
        return EditorTextBorder(fontSize: weight)
    }

    fileprivate func labelRect(_ size: CGSize) -> CGRect {
        let height = max(size.height, textBox?.height ?? 0)
        return CGRect(x: a.x, y: a.y - height, width: max(size.width, textBox?.width ?? 0), height: height)
    }

    var bounds: CGRect {
        if let label {
            let rect = labelRect(label.size())
            return borderStyle?.box(around: rect) ?? rect
        }
        switch kind {
        case .number:
            return CGRect(x: a.x - weight / 2, y: a.y - weight / 2, width: weight, height: weight)
        case .pen, .highlighter:
            let box = strokePath?.boundingBoxOfPath ?? CGRect(origin: a, size: .zero)
            return box.insetBy(dx: -weight / 2, dy: -weight / 2)
        default:
            let rect = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).standardized
            return isMask || magnifier != nil ? rect.integral : rect
        }
    }

    /// One path serves both drawing and selection, including arrowheads and
    /// the empty interiors of hollow shapes. Pen samples omit both endpoints.
    var strokePath: CGPath? {
        let path = CGMutablePath()
        switch kind {
        case .rect: path.addRect(bounds)
        case .ellipse: path.addEllipse(in: bounds)
        case .line:
            path.move(to: a)
            path.addLine(to: b)
        case .arrow:
            let angle = atan2(b.y - a.y, b.x - a.x)
            let head = min(hypot(b.y - a.y, b.x - a.x) * 0.52, weight * 4.2)
            path.move(to: a)
            path.addLine(to: b)
            for offset: CGFloat in [-0.54, 0.54] {
                path.move(to: b)
                path.addLine(to: CGPoint(x: b.x - cos(angle + offset) * head,
                                         y: b.y - sin(angle + offset) * head))
            }
        case .pen(let samples), .highlighter(let samples):
            path.move(to: a)
            for sample in samples { path.addLine(to: sample) }
            path.addLine(to: b)
        default: return nil
        }
        return path
    }

    fileprivate var isDot: Bool {
        guard a == b else { return false }
        switch kind {
        case .pen(let samples), .highlighter(let samples): return samples.isEmpty
        default: return false
        }
    }

    func contains(_ point: CGPoint, tolerance: CGFloat) -> Bool {
        if let clip, !clip.contains(point) { return false }
        if magnifiedFrame?.insetBy(dx: -tolerance, dy: -tolerance).contains(point) == true { return true }
        if case .number = kind { return hypot(point.x - a.x, point.y - a.y) <= weight / 2 + tolerance }
        if isDot {
            return hypot(point.x - a.x, point.y - a.y) <= weight / 2 + tolerance
        }
        if let path = strokePath {
            return path.copy(strokingWithWidth: weight + 2 * tolerance, lineCap: .round,
                             lineJoin: .round, miterLimit: 10).contains(point)
        }
        return bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
    }

    mutating func move(by delta: CGPoint) {
        clip = clip?.offsetBy(dx: delta.x, dy: delta.y)
        a.x += delta.x
        a.y += delta.y
        b.x += delta.x
        b.y += delta.y
        func shifted(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + delta.x, y: p.y + delta.y) }
        switch kind {
        case .pen(let points): kind = .pen(points.map(shifted))
        case .highlighter(let points): kind = .highlighter(points.map(shifted))
        default: break
        }
    }
}

/// Undo states share immutable pixel buffers. Movement and resizing edit geometry only.
struct EditorDocument {
    struct State: Equatable {
        var crop: CGRect
        var marks = [EditorMark]()
        var background: ShotBackground = .none
        var originalClip: CGRect?

        var photos: [EditorMark] { marks.filter { $0.photo != nil } }

        var nextNumber: Int {
            marks.reduce(0) { highest, mark in
                guard case .number(let n) = mark.kind else { return highest }
                return max(highest, n)
            } + 1
        }

        var hasCanvasOverlays: Bool { marks.contains { $0.magnifier != nil || $0.masksMargin } }

        var layers: [EditorMark] {
            // Opaque redactions stay above later filters and annotations.
            let solid = marks.filter { $0.kind == .solid }
            let annotations = marks.filter { $0.photo == nil && $0.kind != .solid }
            guard hasCanvasOverlays else { return photos + annotations + solid }
            let lenses = annotations.filter { $0.magnifier != nil }
            // Keep every redaction above the insets, regardless of edit order.
            return photos + annotations.filter { $0.magnifier == nil && !$0.isMask }
                + lenses + annotations.filter(\.isMask) + solid
        }
    }

    let original: CGImage?
    let scale: CGFloat
    private let density: CGSize
    private(set) var state: State
    private var past: [State] = []
    private var future: [State] = []
    private let initial: State

    // Undo history can outlive a change (draw then delete), or be pruned
    // under the bitmap budget. Compare the current edit to the opened shot.
    var isModified: Bool {
        guard state.crop == initial.crop, state.marks.isEmpty,
              state.originalClip?.contains(initial.crop) != false else { return true }
        let current = state.background
        var baseline = initial.background
        guard current.style == baseline.style else { return true }
        // Removing a background keeps the last slider settings for reuse.
        if current.style == .none { return false }
        // Wallpaper can refresh on focus or when changing displays. Its
        // selected style and adjustments count, not the desktop frame itself.
        if current.style == .wallpaper {
            let blur = baseline.blur
            baseline.useSource(from: current)
            baseline.blur = blur
        }
        return current != baseline
    }

    // Shared across document value copies, never retained by undo states.
    private let blurCache = NSCache<NSString, CGImage>()

    init(image: NSImage, background: ShotBackground = .none, remembered: ShotBackground? = nil) {
        let pixels = StillFormat.pixels(of: image)
        original = pixels
        blurCache.countLimit = 12
        blurCache.totalCostLimit = 32 * 1024 * 1024
        let size = CGSize(width: pixels?.width ?? 1, height: pixels?.height ?? 1)
        // Preserve each axis independently. Integer backing pixels at a
        // fractional point size need not have identical X and Y densities.
        density = CGSize(width: image.size.width > 0 ? size.width / image.size.width : 1,
                         height: image.size.height > 0 ? size.height / image.size.height : 1)
        scale = max(1, density.width)
        var opening = State(crop: CGRect(origin: .zero, size: size), background: background)
        if background == .none, let remembered, remembered.layout(content: size, scale: scale).isValid {
            opening.background = remembered
        }
        initial = opening
        state = opening
    }

    var layout: ShotBackground.Layout {
        state.background.layout(content: state.crop.size, scale: scale)
    }

    var canvas: CGRect { layout.canvas(for: state.crop) }

    mutating func setBackground(_ background: ShotBackground) {
        commit { $0.background = background }
    }

    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }

    mutating func commit(_ edit: (inout State) -> Void) {
        var next = state
        edit(&next)
        if next.crop != state.crop || next.background != state.background {
            let plan = next.background.layout(content: next.crop.size, scale: scale)
            if plan.isValid {
                let canvas = plan.canvas(for: next.crop)
                next.marks = next.marks.compactMap { $0.fittedMagnifier(crop: next.crop, canvas: canvas) }
            }
        }
        guard next != state else { return }
        past.append(state)
        state = next
        future.removeAll()
        // A sequence of deleted or replaced large images should not be kept
        // alive indefinitely by undo. Count each shared bitmap only once.
        if let prior = past.last,
           next.photos.count != prior.photos.count || next.background.imagePixels !== prior.background.imagePixels {
            limitRasterHistory()
        }
    }

    private mutating func limitRasterHistory() {
        var seen = Set<ObjectIdentifier>()
        var bytes = 0
        func include(_ state: State) {
            var pixels = state.photos.compactMap { $0.photo?.pixels }
            if let image = state.background.imagePixels { pixels.append(image) }
            for image in pixels where seen.insert(ObjectIdentifier(image)).inserted {
                bytes += image.height * image.bytesPerRow
            }
        }
        include(state)
        for index in past.indices.reversed() {
            include(past[index])
            if bytes > 480 * 1_024 * 1_024 {
                let retired = min(index + 1, past.count - 1)
                if retired > 0 {
                    past.removeFirst(retired)
                }
                break
            }
        }
    }

    mutating func crop(to proposal: CGRect) {
        let rect = proposal.standardized.integral.intersection(state.crop)
        guard rect.width >= 1, rect.height >= 1 else { return }
        commit { $0.crop = rect }
    }

    mutating func put(_ mark: EditorMark) {
        guard var mark = mark.fittedMagnifier(crop: state.crop, canvas: canvas) else { return }
        if mark.isMask, !state.crop.contains(mark.bounds), state.hasCanvasOverlays { mark.masksMargin = true }
        commit { $0.put(mark) }
    }

    mutating func delete(id: UUID) {
        commit { $0.marks.removeAll { $0.id == id } }
    }

    mutating func undo() {
        guard let previous = past.popLast() else { return }
        future.append(state)
        state = previous
    }

    mutating func redo() {
        guard let next = future.popLast() else { return }
        past.append(state)
        state = next
    }

    /// Flatten into a fresh, output-sized buffer. No source representation, undo state,
    /// mask paths or out-of-bounds pixels are attached to the returned image.
    func flattened() -> NSImage? {
        let plan = layout
        guard plan.isValid, let original,
              let ctx = Self.bitmap(width: Int(plan.size.width), height: Int(plan.size.height), source: original)
        else { return nil }
        ctx.interpolationQuality = .none
        draw(in: ctx, state: state)
        guard let cg = ctx.makeImage() else { return nil }
        let logical = CGSize(width: plan.size.width / density.width, height: plan.size.height / density.height)
        return StillFormat.image(cg, logicalSize: logical)
    }

    private static func bitmap(width: Int, height: Int, source: CGImage) -> CGContext? {
        let space = source.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
        let fallback = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        func make(_ cs: CGColorSpace) -> CGContext? {
            CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                      space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }
        return make(space ?? fallback) ?? make(fallback)
    }

    /// Screen-only content below the editor's ink and redactions. Excluded
    /// from document state, undo history and every export path.
    struct PreviewOverlay {
        let image: CGImage
        let frame: CGRect
    }

    func draw(in ctx: CGContext, state: State, preview: PreviewOverlay? = nil) {
        guard let original else { return }
        let plan = state.background.layout(content: state.crop.size, scale: scale)
        let layers = state.layers
        let overlays = plan.isValid && state.hasCanvasOverlays
        let lenses = layers.filter { $0.magnifier != nil }
        let canvas = plan.canvas(for: state.crop)
        let photos = state.photos
        let ordinary = overlays ? layers.filter { !$0.isMask && $0.magnifier == nil } : layers
        let masks = overlays ? layers.filter(\.isMask) : []

        // Render the same native-resolution art for display and source tiles.
        // This pass has no magnifier callback, so even overlapping, mutually
        // pointing callouts can never sample one another.
        func artwork(_ context: CGContext) {
            context.saveGState()
            defer { context.restoreGState() }
            context.translateBy(x: canvas.minX, y: canvas.minY)
            state.background.draw(in: context, layout: plan) { body in
                body.translateBy(x: -state.crop.minX, y: -state.crop.minY)
                body.clip(to: state.crop)
                drawBase(in: body, state: state, original: original, photos: photos)
                if let preview {
                    body.saveGState()
                    body.interpolationQuality = .none
                    body.draw(preview.image, in: preview.frame)
                    body.restoreGState()
                }
            } annotations: { body in
                state.drawSpotlights(in: body)
                drawMarks(ordinary, in: body, state: state, original: original, photos: photos, area: state.crop)
            }
        }

        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: -canvas.minX, y: -canvas.minY)
        ctx.clip(to: canvas)
        artwork(ctx)
        guard overlays else { return }

        func drawLenses(_ context: CGContext) {
            for mark in lenses {
                let source = mark.bounds
                guard state.crop.contains(source), !source.isEmpty, let lens = mark.magnifier else { continue }
                lens.draw(source: source, ink: mark.ink, weight: mark.weight, in: context) {
                    guard let tile = Self.bitmap(width: Int(source.width), height: Int(source.height), source: original)
                    else { return nil }
                    tile.translateBy(x: -source.minX, y: -source.minY)
                    tile.interpolationQuality = .none
                    artwork(tile)
                    drawMarks(masks, in: tile, state: state, original: original, photos: photos, area: canvas)
                    return tile.makeImage()
                }
            }
        }
        drawLenses(ctx)
        // A mosaic on the destination filters the actual enlarged pixels.
        // Masks are also baked into every source before it leaves its tile.
        drawMarks(masks, in: ctx, state: state, original: original, photos: photos, area: canvas,
                  overlay: lenses.isEmpty ? nil : drawLenses)
    }

    private func drawBase(in ctx: CGContext, state: State, original: CGImage, photos: [EditorMark]) {
        ctx.saveGState()
        if let limit = state.originalClip { ctx.clip(to: limit.isNull ? .zero : limit) }
        ctx.draw(original, in: CGRect(x: 0, y: 0, width: original.width, height: original.height))
        ctx.restoreGState()
        for mark in photos {
            guard let photo = mark.photo, mark.bounds.intersects(ctx.boundingBoxOfClipPath) else { continue }
            ctx.saveGState()
            if let limit = mark.clip { ctx.clip(to: limit) }
            ctx.interpolationQuality = .high
            ctx.draw(photo.pixels, in: mark.bounds)
            ctx.restoreGState()
        }
    }

    private func drawMarks(_ layers: [EditorMark], in ctx: CGContext, state: State, original: CGImage,
                           photos: [EditorMark], area: CGRect, overlay: ((CGContext) -> Void)? = nil) {
        for mark in layers where mark.photo == nil {
            ctx.saveGState()
            defer { ctx.restoreGState() }
            if let limit = mark.clip { ctx.clip(to: limit) }
            ctx.setFillColor(mark.ink.color.cgColor)
            ctx.setStrokeColor(mark.ink.color.cgColor)
            ctx.setLineWidth(mark.weight)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            switch mark.kind {
            case .image, .magnifier: break // Drawn in their own passes.
            case .highlight:
                if mark.highlightStyle == .tint {
                    ctx.setAlpha(mark.highlightOpacity)
                    ctx.fill(mark.bounds)
                }
            case .rect, .ellipse, .line, .arrow, .pen, .highlighter:
                // One stroke operation keeps bends and retraced segments at
                // the same opacity. Separate passes can still build up colour.
                if case .highlighter = mark.kind { ctx.setAlpha(mark.highlightOpacity) }
                if mark.isDot {
                    ctx.fillEllipse(in: mark.bounds)
                } else if let path = mark.strokePath {
                    ctx.addPath(path)
                    ctx.strokePath()
                }
            case .filledRect:
                ctx.fill(mark.bounds)
            case .text:
                guard let label = mark.label else { continue }
                let size = label.size()
                let rect = mark.labelRect(size)
                mark.borderStyle?.draw(around: rect, ink: mark.ink, in: ctx)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
                // Extra height expands the box downwards. Keep the first
                // line anchored exactly where it was while typing.
                label.draw(at: CGPoint(x: mark.a.x, y: mark.a.y - size.height))
                NSGraphicsContext.restoreGraphicsState()
            case .number(let index):
                drawNumber(index, mark: mark, in: ctx)
            case .solid:
                ctx.setShouldAntialias(false)
                ctx.setBlendMode(.copy)
                ctx.fill(mark.bounds)
            case .mosaic, .blur:
                let region = mark.bounds.intersection(mark.clip ?? area).intersection(area)
                // A small sample or a scrolling viewport need not build a
                // full blur tile for a redaction outside the drawing clip.
                guard !region.isEmpty, region.intersects(ctx.boundingBoxOfClipPath) else { continue }
                ctx.setShouldAntialias(false)
                ctx.setBlendMode(.copy)
                ctx.interpolationQuality = mark.kind == .mosaic ? .none : .high
                let masks = state.marks.filter { $0.kind == .solid && $0.bounds.intersects(region) }
                let filtersInset = overlay != nil && state.marks.contains { $0.magnifiedFrame?.intersects(region) == true }
                if let output = effect(mark, original: original, region: region, masks: masks, state: state,
                                       photos: photos, overlay: filtersInset ? overlay : nil) {
                    ctx.draw(output, in: region)
                } else {
                    // Never export an unobscured region if a filter fails.
                    ctx.setFillColor(NSColor.black.cgColor)
                    ctx.fill(region)
                }
            }
        }
    }

    private func drawNumber(_ index: Int, mark: EditorMark, in ctx: CGContext) {
        let size = mark.weight
        let darkText = [.white, .orange, .yellow, .green].contains(mark.ink)
        let contrast = darkText ? NSColor.black : NSColor.white
        ctx.fillEllipse(in: mark.bounds)
        ctx.setStrokeColor(contrast.withAlphaComponent(0.85).cgColor)
        ctx.setLineWidth(size * 0.05)
        ctx.strokeEllipse(in: mark.bounds.insetBy(dx: size * 0.025, dy: size * 0.025))

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let value = String(index)
        let fontSize = min(size * 0.58, size * 1.15 / CGFloat(value.count))
        let text = NSAttributedString(string: value, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold),
            .foregroundColor: contrast
        ])
        text.draw(at: CGPoint(x: mark.a.x - text.size().width / 2, y: mark.a.y - text.size().height / 2))
    }

    private func effect(_ mark: EditorMark, original: CGImage, region: CGRect, masks: [EditorMark],
                        state: State, photos: [EditorMark], overlay: ((CGContext) -> Void)?) -> CGImage? {
        // Never sample beyond the crop or bleed protected pixels across a mask's edge.
        let key = "\(region.minX),\(region.minY),\(region.width),\(region.height),\(mark.weight)" as NSString
        let simple = photos.isEmpty && state.originalClip == nil && state.background.style == .none && overlay == nil
        let cacheable = simple && masks.isEmpty
        if mark.kind == .blur && cacheable, let cached = blurCache.object(forKey: key) { return cached }
        let source = CGRect(x: region.minX, y: CGFloat(original.height) - region.maxY,
                            width: region.width, height: region.height)
        let part: CGImage
        if mark.kind == .blur || !masks.isEmpty || !simple {
            guard let buffer = Self.bitmap(width: Int(region.width), height: Int(region.height), source: original)
            else { return nil }
            buffer.translateBy(x: -region.minX, y: -region.minY)
            if state.background.style != .none {
                let plan = state.background.layout(content: state.crop.size, scale: scale)
                let canvas = plan.canvas(for: state.crop)
                if plan.isValid { state.background.paint(in: buffer, canvas: canvas, scale: scale) }
            }
            buffer.interpolationQuality = .none
            buffer.saveGState()
            buffer.clip(to: state.crop)
            drawBase(in: buffer, state: state, original: original, photos: photos)
            buffer.restoreGState()
            overlay?(buffer)
            buffer.setShouldAntialias(false)
            for mask in masks {
                buffer.setFillColor(mask.ink.color.cgColor)
                let protected = mask.bounds.intersection(mask.clip ?? region).intersection(region)
                if !protected.isEmpty { buffer.fill(protected) }
            }
            if mark.kind == .blur {
                guard let result = Self.blur(buffer, radius: mark.weight, source: original) else { return nil }
                if cacheable {
                    blurCache.setObject(result, forKey: key, cost: result.bytesPerRow * result.height)
                }
                return result
            }
            guard let protected = buffer.makeImage() else { return nil }
            part = protected
        } else {
            guard let tile = original.cropping(to: source) else { return nil }
            part = tile
        }
        let w = max(1, Int(region.width / max(2, mark.weight)))
        let h = max(1, Int(region.height / max(2, mark.weight)))
        guard let sample = Self.bitmap(width: w, height: h, source: original) else { return nil }
        sample.interpolationQuality = .high
        sample.draw(part, in: CGRect(x: 0, y: 0, width: w, height: h))
        return sample.makeImage()
    }

    /// Three box convolutions approximate Gaussian blur. They work on the
    /// premultiplied channels of a cropped tile, with no GPU dependencies.
    static func blur(_ input: CGContext, radius: CGFloat, source: CGImage) -> CGImage? {
        guard let output = bitmap(width: input.width, height: input.height, source: source),
              let sourceBytes = input.data, let destinationBytes = output.data else { return nil }
        defer { withExtendedLifetime(input) {} }
        let width = vImagePixelCount(input.width), height = vImagePixelCount(input.height)
        let kernel = 2 * UInt32(max(1, radius.rounded())) + 1
        var from = vImage_Buffer(data: sourceBytes, height: height, width: width, rowBytes: input.bytesPerRow)
        var to = vImage_Buffer(data: destinationBytes, height: height, width: width, rowBytes: output.bytesPerRow)
        for _ in 0..<3 {
            let status = vImageBoxConvolve_ARGB8888(&from, &to, nil, 0, 0, kernel, kernel, nil,
                                                    vImage_Flags(kvImageEdgeExtend))
            guard status == kvImageNoError else { return nil }
            swap(&from, &to)
        }
        return output.makeImage()
    }
}
