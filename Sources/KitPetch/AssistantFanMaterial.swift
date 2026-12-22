import Accelerate
import AppKit
import SwiftUI

/// One mask for the whole fan. No desktop pixels or duplicate glass rims
/// can appear between sectors, regardless of the wallpaper underneath.
private struct LiquidGeometry {
    let path: CGPath
    let radius: CGFloat
    let opacity: CGFloat
    let feather: CGFloat

    let scale: CGFloat

    @MainActor init(_ state: FanFrame, scale: CGFloat = 1) {
        self.scale = scale
        let outline = FanArt.outline(state)
        var transform = CGAffineTransform(scaleX: scale, y: scale)
        path = scale == 1 ? outline : (outline.copy(using: &transform) ?? outline)
        feather = FanArt.requiresSolid ? 0 : state.feather * scale
        radius = state.lensRadius * scale
        opacity = state.reduced ? (state.amount.max() ?? 0) : 1
    }

    func mask(size: CGSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            c.saveGState()
            defer { c.restoreGState() }
            c.translateBy(x: rect.midX, y: rect.midY)
            c.setFillColor(NSColor.white.cgColor)
            let box = path.boundingBoxOfPath.integral.insetBy(dx: -21, dy: -21)
            guard let image = FeatherMask.rasterize(path, in: box, sigma: feather)?.makeImage() else {
                return false
            }
            c.saveGState()
            c.setAlpha(opacity)
            c.clip(to: box, mask: image)
            c.fill(box)
            c.restoreGState()
            if opacity < 1 {
                c.setAlpha(1)
                c.fillEllipse(in: CGPoint.zero.box(2 * radius))
            }
            return true
        }
    }
}

@available(macOS 26.0, *)
private struct LiquidOutline: Shape {
    let outline: Path
    func path(in rect: CGRect) -> Path {
        outline.applying(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: rect.midX, ty: rect.midY))
    }
}

@available(macOS 26.0, *)
private struct NativeLenses: View {
    let geometry: LiquidGeometry

    var body: some View {
        // Let the material extend beyond the edge. A glass rim at the hit
        // boundary would cut the soft fade in half.
        Color.clear
            .glassEffect(.regular, in: Rectangle())
            .mask {
                ZStack {
                    LiquidOutline(outline: Path(geometry.path))
                        .fill(.white)
                        .blur(radius: geometry.feather)
                        .opacity(geometry.opacity)
                    if geometry.opacity < 1 {
                        Circle()
                            .frame(width: geometry.radius * 2, height: geometry.radius * 2)
                            .blur(radius: 1.5 * geometry.scale)
                    }
                }
            }
            .transaction { $0.disablesAnimations = true }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Use the same system materials as ClipboardGlass. Keep the content layer
/// separate so that only the rim and shadows are feathered.
@MainActor final class NativeLiquid: NSView {
    private let redraw: (LiquidGeometry) -> Void
    private var last = FanFrame()
    private var lastScale: CGFloat = 1
    override init(frame: CGRect) {
        let local = CGRect(origin: .zero, size: frame.size)
        let start = LiquidGeometry(FanFrame())
        let material: NSView
        if #available(macOS 26.0, *) {
            let host = NSHostingView(rootView: NativeLenses(geometry: start))
            host.sizingOptions = []
            redraw = { host.rootView = NativeLenses(geometry: $0) }
            material = host
        } else {
            let effect = NSVisualEffectView(frame: local)
            effect.blendingMode = .behindWindow
            effect.material = .popover
            effect.state = .active
            effect.maskImage = start.mask(size: local.size)
            redraw = { effect.maskImage = $0.mask(size: effect.bounds.size) }
            material = effect
        }
        super.init(frame: frame)
        material.frame = local
        material.autoresizingMask = [.width, .height]
        addSubview(material)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(_ state: FanFrame, scale: CGFloat) {
        guard
            last.layout != state.layout || last.amount != state.amount || last.focus != state.focus
                || last.pressed != state.pressed || last.hub != state.hub || last.hubHover != state.hubHover
                || last.reduced != state.reduced || lastScale != scale
        else { return }
        last = state
        lastScale = scale
        redraw(LiquidGeometry(state, scale: scale))
    }
}

/// NSView siblings prevent clearing the glass while repainting the icon layer.
@MainActor final class FanStage: NSView {
    let fan: FanView
    let surface: NativeLiquid
    init(_ view: FanView) {
        fan = view
        surface = NativeLiquid(frame: view.bounds)
        super.init(frame: view.frame)
        view.frame = bounds
        view.wantsLayer = true
        view.autoresizingMask = [.width, .height]
        surface.autoresizingMask = [.width, .height]
        addSubview(surface)
        addSubview(view)
        view.surface = surface
        view.refreshMaterial()
    }
    required init?(coder: NSCoder) { nil }
}

extension FanFrame {
    // Standard deviation in points. Keep the launcher legible in its 52 pt
    // panel and widen the fringe as the glass grows out of the hub.
    var feather: CGFloat {
        let spread = amount.indices.map(visibleRadius).max() ?? lensRadius
        let resting: CGFloat = 1.5
        let expanded: CGFloat = 4.5
        return resting + (expanded - resting) * Motion.clamp((spread - lensRadius) / 65)
    }
}

/// Only the silhouette is filtered. The glass, its icons and the pointer
/// geometry are never rasterized together. One channel at point resolution
/// suffices for the soft shadows even on a Retina screen.
enum FeatherMask {
    static func rasterize(_ path: CGPath, in box: CGRect, sigma: CGFloat, scale: CGFloat = 1) -> CGContext? {
        let width = Int((box.width * scale).rounded())
        let height = Int((box.height * scale).rounded())
        func plane() -> CGContext? {
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        }
        guard width > 0, height > 0, let source = plane() else { return nil }
        source.setFillColor(gray: 0, alpha: 1)
        source.fill(CGRect(x: 0, y: 0, width: width, height: height))
        source.scaleBy(x: scale, y: scale)
        source.translateBy(x: -box.minX, y: -box.minY)
        source.setFillColor(gray: 1, alpha: 1)
        source.addPath(path)
        source.fillPath()
        guard sigma > 0, let scratch = plane(), let a = source.data, let b = scratch.data else { return source }
        // Three equal box passes approximate a Gaussian with sigma ≈ kernel/2.
        var from = vImage_Buffer(data: a, height: UInt(height), width: UInt(width), rowBytes: source.bytesPerRow)
        var to = vImage_Buffer(data: b, height: UInt(height), width: UInt(width), rowBytes: scratch.bytesPerRow)
        let kernel = 2 * UInt32(sigma * scale) + 1
        for _ in 0..<3 {
            let error = vImageBoxConvolve_Planar8(
                &from, &to, nil, 0, 0, kernel, kernel, 0,
                vImage_Flags(kvImageBackgroundColorFill))
            guard error == kvImageNoError else { return source }
            swap(&from, &to)
        }
        withExtendedLifetime(source) {}
        return scratch
    }
}
