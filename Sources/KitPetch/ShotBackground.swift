import AppKit
import Darwin

/// Content coordinates are native pixels with a bottom-left origin. Controls
/// use points so the same preset works for Retina and standard displays.
struct ShotBackground: Equatable, Sendable {
    enum Style: Equatable, Sendable, Codable {
        case none, transparent, gradient(Int), solid(UInt32), image, wallpaper
    }

    var style: Style {
        didSet { if oldValue != style { photo = nil } }
    }
    var padding: CGFloat
    var cornerRadius: CGFloat
    var shadow: CGFloat
    var blur: CGFloat
    var ratio: CGFloat?
    var alignment: Int
    private var photo: BackgroundPhoto?
    var hasImage: Bool { photo != nil }
    var imagePixels: CGImage? { photo?.image }

    static let none = ShotBackground()
    static let wallpaper = ShotBackground(style: .wallpaper)
    static let ratios: [(String, CGFloat)] = [
        ("1∶1", 1), ("4∶3", 4/3), ("3∶2", 3/2), ("16∶9", 16/9),
        ("3∶4", 3/4), ("2∶3", 2/3), ("9∶16", 9/16)
    ]

    static let gradientNames = palettes.map { $0.0 }

    init(style: Style = .none, padding: CGFloat = 48, cornerRadius: CGFloat = 12,
         shadow: CGFloat = 24, blur: CGFloat = 0, ratio: CGFloat? = nil, alignment: Int = 4) {
        self.style = style
        self.padding = padding
        self.cornerRadius = cornerRadius
        self.shadow = shadow
        self.blur = blur
        self.ratio = ratio
        self.alignment = alignment
    }

    mutating func useSource(from source: ShotBackground) {
        style = source.style
        photo = source.photo
        blur = source.blur
    }

    static func load(_ url: URL) -> ShotBackground? {
        guard let image = try? EditorPhoto.read(url) else { return nil }
        var background = ShotBackground(style: .image)
        background.photo = BackgroundPhoto(image)
        return background
    }

    // Consecutive window captures can share the same large immutable wallpaper.
    private static let imageCache: NSCache<NSString, BackgroundPhoto> = {
        let cache = NSCache<NSString, BackgroundPhoto>()
        cache.countLimit = 2
        cache.totalCostLimit = 100 * 1_024 * 1_024
        return cache
    }()

    static func cachedImage(_ url: URL) -> ShotBackground? {
        guard let local = EditorPhoto.localURL(url) else { return nil }
        var file = stat()
        guard lstat(local.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG,
              file.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        let stamp = file.st_ctimespec
        let key = "\(file.st_dev)|\(file.st_ino)|\(file.st_size)|\(stamp.tv_sec)|\(stamp.tv_nsec)" as NSString
        if let cached = imageCache.object(forKey: key) {
            var background = ShotBackground(style: .image)
            background.photo = cached
            return background
        }
        guard let loaded = load(url), let photo = loaded.photo else { return nil }
        imageCache.setObject(photo, forKey: key, cost: photo.image.bytesPerRow * photo.image.height)
        return loaded
    }

    static func wallpaper(_ frame: CGImage) -> ShotBackground {
        var result = ShotBackground.wallpaper
        result.photo = BackgroundPhoto(EditorPhoto(pixels: frame))
        return result
    }

    struct Layout: Equatable, Sendable {
        let size: CGSize
        let content: CGRect
        let scale: CGFloat
        let isValid: Bool
    }

    func layout(content: CGSize, scale: CGFloat) -> Layout {
        func fits(_ size: CGSize) -> Bool {
            (1...32_768).contains(size.width) && (1...32_768).contains(size.height) &&
                size.width * size.height <= 64_000_000
        }
        let pixels = CGSize(width: ceil(content.width), height: ceil(content.height))
        let safe = fits(pixels) ? pixels : CGSize(width: 1, height: 1)
        let invalid = Layout(size: safe, content: CGRect(origin: .zero, size: safe), scale: 1, isValid: false)
        guard fits(pixels), scale.isFinite, scale > 0 else { return invalid }
        if style == .none {
            return Layout(size: pixels, content: CGRect(origin: .zero, size: pixels), scale: scale, isValid: true)
        }
        guard padding.isFinite, shadow.isFinite, cornerRadius.isFinite, blur.isFinite else { return invalid }
        let margin = (max(0, padding) * scale).rounded()
        let minimum = CGSize(width: pixels.width + 2 * margin, height: pixels.height + 2 * margin)
        var size = minimum
        if let ratio {
            guard ratio.isFinite, ratio > 0 else { return invalid }
            // Expand one dimension only. Never resample the user's screenshot.
            if size.width / size.height < ratio { size.width = ceil(size.height * ratio) }
            else { size.height = ceil(size.width / ratio) }
        }
        guard fits(size) else { return invalid }
        let cell = (0...8).contains(alignment) ? alignment : 4
        let x = margin + ((size.width - minimum.width) * CGFloat(cell % 3) / 2).rounded()
        let y = margin + ((size.height - minimum.height) * CGFloat(2 - cell / 3) / 2).rounded()
        return Layout(size: size, content: CGRect(origin: CGPoint(x: x, y: y), size: pixels),
                      scale: scale, isValid: true)
    }

    /// The base artwork also supplies the window silhouette. Draw annotations
    /// only on the final canvas so they cannot cast shadows into the margin.
    func draw(in ctx: CGContext, layout: Layout, base: (CGContext) -> Void,
              annotations: (CGContext) -> Void = { _ in }) {
        let rect = layout.content
        let canvas = CGRect(origin: .zero, size: layout.size)
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: canvas)
        if style != .none && layout.isValid {
            paint(in: ctx, canvas: canvas, scale: layout.scale)

            let radius = min(rect.width / 2, rect.height / 2, max(0, cornerRadius * layout.scale))
            let shape = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            if shadow > 0 && rect != canvas {
                // Use the same outline for the caster and its knockout. Keep
                // the original alpha for the image itself, including soft edges.
                let outline = Self.shadowOutline(in: rect, clippedTo: shape, base: base)
                ctx.saveGState()
                ctx.setShouldAntialias(false)
                ctx.addRect(canvas)
                ctx.addPath(outline)
                ctx.clip(using: .evenOdd)
                let unit = ctx.convertToDeviceSpace(CGSize(width: 1, height: 0))
                let spread = min(512, shadow * layout.scale * hypot(unit.width, unit.height))
                ctx.setShadow(offset: CGSize(width: 0, height: -spread * 0.22), blur: spread,
                              color: CGColor(gray: 0, alpha: 0.38))
                ctx.setFillColor(CGColor(gray: 0, alpha: 1))
                ctx.addPath(outline)
                ctx.fillPath()
                ctx.restoreGState()
            }
            ctx.addPath(shape)
            ctx.clip()
        }
        ctx.translateBy(x: rect.minX, y: rect.minY)
        base(ctx)
        annotations(ctx)
    }

    /// Probe in source pixels, independent of editor zoom. Keep the tile
    /// bounded even for a very large window, zooming out only if necessary.
    private static func shadowOutline(in rect: CGRect, clippedTo shape: CGPath,
                                      base: (CGContext) -> Void) -> CGPath {
        let extent = min(rect.width, rect.height) / 2
        let side = min(128, floor(extent))
        let tile = CGRect(x: 0, y: 0, width: side, height: side)
        guard side > 1, let probe = bitmap(tile.size, space: nil) else { return shape }
        probe.interpolationQuality = .none
        let cuts = CGMutablePath()
        for dx: CGFloat in [1, -1] {
            for dy: CGFloat in [1, -1] {
                var reach = side
                while true {
                    // Map distances from this corner into the canvas. Mirror
                    // the probe so its first bitmap row always faces the edge.
                    let corner = CGAffineTransform(a: dx * reach / side, b: 0, c: 0, d: dy * reach / side,
                        tx: dx > 0 ? rect.minX : rect.maxX, ty: dy > 0 ? rect.minY : rect.maxY)
                    probe.clear(tile)
                    probe.saveGState()
                    probe.translateBy(x: 0, y: side)
                    probe.scaleBy(x: 1, y: -1)
                    probe.concatenate(corner.inverted())
                    probe.translateBy(x: rect.minX, y: rect.minY)
                    base(probe)
                    probe.restoreGState()

                    if let cut = cornerCut(probe) {
                        if !cut.isEmpty { cuts.addPath(cut, transform: corner) }
                        break
                    }
                    guard reach < extent else { break }
                    reach = min(extent, 2 * reach)
                }
            }
        }
        return cuts.isEmpty ? shape : shape.subtracting(cuts)
    }

    /// Only remove transparent runs connected to both outer edges. Each
    /// row can narrow the run, never widen it into an interior hole. A nil
    /// result means the arc did not reach both edges within this tile.
    private static func cornerCut(_ probe: CGContext) -> CGPath? {
        guard let buffer = probe.data else { return nil }
        defer { withExtendedLifetime(probe) {} }
        let cut = CGMutablePath()
        guard buffer.load(fromByteOffset: 3, as: UInt8.self) == 0 else { return cut }
        cut.move(to: .zero)
        var span = probe.width
        for y in 0..<probe.height {
            let row = buffer.advanced(by: y * probe.bytesPerRow).assumingMemoryBound(to: UInt8.self)
            var x = 0
            while x < span && row[4 * x + 3] == 0 { x += 1 }
            guard x < probe.width else { return nil }
            cut.addLine(to: CGPoint(x: x, y: y))
            if x == 0 {
                cut.closeSubpath()
                return cut
            }
            cut.addLine(to: CGPoint(x: x, y: y + 1))
            span = x
        }
        return nil
    }

    func applying(to image: NSImage) -> NSImage? {
        guard style != .none else { return image }
        guard image.size.width.isFinite, image.size.height.isFinite, image.size.width > 0, image.size.height > 0,
              let original = StillFormat.pixels(of: image) else { return nil }
        let pixels = CGSize(width: original.width, height: original.height)
        let sx = pixels.width / image.size.width, sy = pixels.height / image.size.height
        let plan = layout(content: pixels, scale: max(1, sx))
        guard plan.isValid, sx.isFinite, sx > 0, sy.isFinite, sy > 0,
              let ctx = Self.bitmap(plan.size, space: original.colorSpace) else { return nil }
        draw(in: ctx, layout: plan) { ctx in
            ctx.interpolationQuality = .none
            ctx.draw(original, in: CGRect(origin: .zero, size: pixels))
        }
        guard let output = ctx.makeImage() else { return nil }
        return StillFormat.image(output, logicalSize: CGSize(width: plan.size.width / sx, height: plan.size.height / sy))
    }

    static func bitmap(_ size: CGSize, space: CGColorSpace?) -> CGContext? {
        func make(_ space: CGColorSpace) -> CGContext? {
            CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                      bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }
        if let space, space.model == .rgb, let context = make(space) { return context }
        return make(CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB())
    }

    func thumbnail(side: Int = 96) -> CGImage? {
        guard (1...512).contains(side) else { return nil }
        let size = CGSize(width: side, height: side)
        guard let ctx = Self.bitmap(size, space: nil) else { return nil }
        paint(in: ctx, canvas: CGRect(origin: .zero, size: size), scale: CGFloat(side) / 640)
        return ctx.makeImage()
    }

    /// Filtering a translucent part of a screenshot uses the same backdrop
    /// placement as the final output, even in a translated tile context.
    func paint(in ctx: CGContext, canvas target: CGRect, scale: CGFloat) {
        guard !target.isEmpty, !target.isInfinite, scale.isFinite, scale > 0 else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: target)
        ctx.translateBy(x: target.minX, y: target.minY)
        let canvas = CGRect(origin: .zero, size: target.size)
        switch style {
        case .none, .transparent:
            return
        case .solid(let rgb):
            ctx.setFillColor(Self.color(rgb))
            ctx.fill(canvas)
        case .gradient(let index):
            Self.gradient(index, in: ctx, canvas: canvas)
        case .wallpaper, .image:
            guard let photo, let image = photo.backdrop(canvas: canvas.size, blur: blur * scale) else {
                // Never present an unrelated gradient as the current wallpaper.
                if style == .image { Self.gradient(0, in: ctx, canvas: canvas) }
                return
            }
            let w = CGFloat(image.width), h = CGFloat(image.height)
            let factor = max(canvas.width / w, canvas.height / h)
            let size = CGSize(width: w * factor, height: h * factor)
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: canvas.midX - size.width / 2, y: canvas.midY - size.height / 2,
                                       width: size.width, height: size.height))
        }
    }
}

private extension ShotBackground {
    // Two soft pools of light over a three-stop diagonal wash. Keeping the
    // control points normalized avoids cutting off highlights in portrait crops.
    static let palettes: [(String, UInt32, UInt32, UInt32, UInt32, UInt32)] = [
        ("海湾", 0x3E529E, 0x739DF3, 0x96E5ED, 0xB3ADFF, 0x57F5D6),
        ("蜜桃", 0xE26273, 0xFF9169, 0xFFD4A2, 0xFFB2C0, 0xFCE379),
        ("暮色", 0x382763, 0x8F65DD, 0xFF9AC8, 0x546BED, 0xFFB178),
        ("薄荷", 0x117278, 0x4EBFB2, 0xCEEFBD, 0x88EBEF, 0xDDFD8E),
        ("晴雪", 0x96AEC6, 0xDDE9F3, 0xE7ECF7, 0xCBC8FA, 0xFFFDF6),
        ("紫藤", 0x6548BA, 0xAF95F1, 0xF2D3FC, 0x91BDFF, 0xFFA5E6),
        ("夕照", 0x8B3C6E, 0xEC6570, 0xF7B35D, 0xE396F5, 0xFFE47C),
        ("松林", 0x0E443F, 0x28987F, 0xA0C384, 0x28B4A8, 0xD1EB9B),
        ("沙岸", 0xAA836C, 0xE1C4A4, 0xFAE9C8, 0xFFDED7, 0xFFFAE8),
        ("星夜", 0x090D23, 0x242B60, 0x43307F, 0x036487, 0x8F48BC),
        ("晨霞", 0xDD6499, 0xEA95BE, 0xFFCFB3, 0xCE86FF, 0xFFF2A7),
        ("云海", 0x306DAD, 0x78BED6, 0xFFCDA2, 0x6FD9DF, 0xFFE4B0),
        ("琥珀", 0xB55815, 0xEB8833, 0xFCD67A, 0xFB7055, 0xFFEDAC),
        ("极光", 0x292855, 0x386DB0, 0x62D7C9, 0xAC4BD2, 0x86FBE0),
        ("石墨", 0x111520, 0x343A48, 0x737D90, 0x565263, 0xA7B5C0)
    ]

    static func color(_ rgb: UInt32, alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: alpha)
    }

    static func gradient(_ index: Int, in ctx: CGContext, canvas: CGRect) {
        let (_, deep, middle, light, first, second) = palettes[palettes.indices.contains(index) ? index : 0]
        let space = CGColorSpace(name: CGColorSpace.sRGB)
        ctx.scaleBy(x: canvas.width, y: canvas.height)
        if let base = CGGradient(colorsSpace: space, colors: [color(light), color(middle), color(deep)] as CFArray,
                                 locations: nil) {
            ctx.drawLinearGradient(base, start: CGPoint(x: 0, y: 1), end: CGPoint(x: 1, y: 0), options: [])
        }
        for (colorCode, origin) in [(first, CGPoint(x: 0.90, y: 1)), (second, CGPoint(x: 0.09, y: -0.04))] {
            let colors = [color(colorCode, alpha: 0.96), color(colorCode, alpha: 0.54), color(colorCode, alpha: 0)]
            if let wash = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil) {
                ctx.drawRadialGradient(wash, startCenter: origin, startRadius: 0, endCenter: origin,
                                       endRadius: 0.78, options: [])
            }
        }
    }
}

/// The cache follows the immutable image across undo/redo. NSCache is
/// thread-safe and only holds reduced-resolution background rasters.
private final class BackgroundPhoto: Equatable, @unchecked Sendable {
    let image: CGImage
    private let blurred = NSCache<NSNumber, CGImage>()

    init(_ photo: EditorPhoto) {
        image = photo.pixels
        blurred.countLimit = 3
        blurred.totalCostLimit = 14 * 1_024 * 1_024
    }

    static func == (lhs: BackgroundPhoto, rhs: BackgroundPhoto) -> Bool { lhs.image === rhs.image }

    func backdrop(canvas: CGSize, blur: CGFloat) -> CGImage? {
        guard blur.isFinite, blur > 0 else { return image }
        // Filtering happens before the screenshot is drawn. A redaction or
        // cropped-out pixel can never be sampled into the margin.
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let fit = max(canvas.width / w, canvas.height / h)
        let reduction = min(1, 1_536 / max(w, h))
        let size = CGSize(width: max(1, (w * reduction).rounded()), height: max(1, (h * reduction).rounded()))
        let radius = max(1, min(128, (blur * reduction / fit).rounded()))
        let key = NSNumber(value: Int(radius))
        if let previous = blurred.object(forKey: key) { return previous }
        guard let input = ShotBackground.bitmap(size, space: image.colorSpace) else { return nil }
        input.interpolationQuality = .high
        input.draw(image, in: CGRect(origin: .zero, size: size))
        guard let result = EditorDocument.blur(input, radius: radius, source: image) else { return nil }
        blurred.setObject(result, forKey: key, cost: result.bytesPerRow * result.height)
        return result
    }
}
