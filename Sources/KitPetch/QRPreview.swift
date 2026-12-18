import AppKit
import SwiftUI

/// View coordinates are points, image coordinates are pixels. Compute one
/// transform for drawing, hit testing and positioning the adjacent card.
struct QRViewport {
    let pixels: CGSize
    let size: CGSize
    let density: CGFloat
    let frame: CGRect
    let scale: CGFloat
    let pan: CGPoint

    init(pixels: CGSize, size: CGSize, density: CGFloat, scale: CGFloat? = nil, pan: CGPoint = .zero) {
        self.pixels = pixels
        self.size = size
        self.density = max(1, density)
        let fit = min(2, max(1, size.width - 24) / max(1, pixels.width),
                      max(1, size.height - 24) / max(1, pixels.height))
        let factor = max(fit, min(8, scale ?? fit))
        self.scale = factor
        let width = factor * pixels.width, height = factor * pixels.height
        let x = max(0, (width - size.width) / 2), y = max(0, (height - size.height) / 2)
        self.pan = CGPoint(x: min(x, max(-x, pan.x)), y: min(y, max(-y, pan.y)))
        let d = self.density
        frame = CGRect(x: (((size.width - width) / 2 + self.pan.x) * d).rounded() / d,
                       y: (((size.height - height) / 2 + self.pan.y) * d).rounded() / d,
                       width: width, height: height)
    }

    func zoomed(by factor: CGFloat, around point: CGPoint) -> Self {
        let target = Self(pixels: pixels, size: size, density: density, scale: scale * factor)
        let ratio = target.scale / scale
        return Self(pixels: pixels, size: size, density: density, scale: target.scale,
                    pan: CGPoint(x: pan.x * ratio + (point.x - size.width / 2) * (1 - ratio),
                                 y: pan.y * ratio + (point.y - size.height / 2) * (1 - ratio)))
    }

    func project(_ rect: CGRect) -> CGRect {
        CGRect(x: frame.minX + scale * rect.minX, y: frame.minY + scale * rect.minY,
               width: scale * rect.width, height: scale * rect.height)
    }

    func hit(_ point: CGPoint, codes: [ShotQRCode]) -> ShotQRCode? {
        guard frame.contains(point), CGRect(origin: .zero, size: size).contains(point) else { return nil }
        let pixel = CGPoint(x: (point.x - frame.minX) / scale, y: (point.y - frame.minY) / scale)
        return codes.filter { $0.contains(pixel) }.min { left, right in
            hypot(left.bounds.midX - pixel.x, left.bounds.midY - pixel.y) <
                hypot(right.bounds.midX - pixel.x, right.bounds.midY - pixel.y)
        }
    }

    /// Prefer an adjacent free side. Clamp into the window *before* scoring
    /// areas, so a clamped card never needlessly obscures its source or a peer.
    func placement(for code: ShotQRCode, among codes: [ShotQRCode], card: CGSize) -> CGRect {
        let window = CGRect(origin: .zero, size: size)
        let safe = window.insetBy(dx: 12, dy: 12)
        let visible = project(code.bounds).intersection(window)
        let area = visible.isEmpty ? CGRect(x: safe.midX, y: safe.midY, width: 0, height: 0) : visible
        let gap: CGFloat = 12
        let frames = codes.map { project($0.bounds).intersection(safe) }
        func penalty(_ rect: CGRect) -> CGFloat {
            frames.reduce(0) { total, target in
                let overlap = target.intersection(rect.insetBy(dx: -6, dy: -6))
                guard !overlap.isEmpty else { return total }
                return total + overlap.width * overlap.height / max(1, target.width * target.height)
            }
        }
        // A compact card often fits between adjacent codes where a regular
        // card would swallow part of the next click target.
        let options: [CGRect] = [card.width, min(card.width, 300)].flatMap { width in
            let cx = area.midX - width / 2, cy = area.midY - card.height / 2
            let choices = [
                CGPoint(x: area.maxX + gap, y: cy), CGPoint(x: area.minX - gap - width, y: cy),
                CGPoint(x: cx, y: area.maxY + gap), CGPoint(x: cx, y: area.minY - gap - card.height)
            ]
            return choices.map { point in
                CGRect(x: max(safe.minX, min(point.x, safe.maxX - width)),
                       y: max(safe.minY, min(point.y, safe.maxY - card.height)),
                       width: min(width, safe.width), height: min(card.height, safe.height))
            }
        }
        return options.min(by: { penalty($0) < penalty($1) }) ?? .zero
    }
}

@MainActor
final class QRPreviewSession: ObservableObject {
    let codes: [ShotQRCode]
    private let copy: (String) -> Bool
    private let open: (URL, @escaping (Bool) -> Void) -> Void
    @Published private(set) var selected: ShotQRCode?
    @Published private(set) var expanded = false
    @Published private(set) var feedback: String?
    @Published private(set) var openFailed = false
    var onLayout: (() -> Void)?

    init(codes: [ShotQRCode], copy: @escaping (String) -> Bool,
         open: @escaping (URL, @escaping (Bool) -> Void) -> Void) {
        self.codes = codes
        self.copy = copy
        self.open = open
    }

    func select(_ code: ShotQRCode?) {
        selected = code
        feedback = nil
        openFailed = false
        expanded = false
        onLayout?()
    }

    func toggle(_ id: UUID) {
        guard let selected, id == selected.id, selected.webURL != nil else { return }
        expanded.toggle()
        onLayout?()
    }

    func copyContent(_ id: UUID) {
        guard let selected, id == selected.id else { return }
        feedback = copy(selected.payload) ? "已复制" : "复制失败"
    }

    func openWeb(_ id: UUID) {
        guard let selected, id == selected.id, let url = selected.webURL else { return }
        open(url) { [weak self] success in
            guard let self, self.selected?.id == id else { return }
            openFailed = !success
        }
    }
}

struct QRInfoCard: View {
    @ObservedObject var session: QRPreviewSession
    private let radius: CGFloat = 18

    var body: some View {
        if let code = session.selected {
            let domain = code.domain
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: domain == nil ? "text.alignleft" : "globe")
                        .font(.system(size: 15, weight: .medium)).foregroundStyle(KP.accent)
                    Text(verbatim: domain ?? "二维码内容").font(.system(size: 15, weight: .semibold))
                        .lineLimit(1).truncationMode(.head)
                    Spacer(minLength: 2)
                    Button { session.select(nil) } label: {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .background(KP.keyFace, in: Circle())
                    }.buttonStyle(.plain).accessibilityLabel("收起详情")
                }
                if domain != nil {
                    HStack {
                        Button { session.toggle(code.id) } label: {
                            HStack(spacing: 5) {
                                Text(session.expanded ? "收起完整地址" : "查看完整地址")
                                Image(systemName: session.expanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                        }.buttonStyle(.plain).foregroundStyle(KP.accent)
                        if session.openFailed {
                            Spacer()
                            Text("无法打开浏览器").foregroundStyle(.secondary)
                        }
                    }.font(.system(size: 12))
                }
                if domain == nil || session.expanded {
                    ScrollView {
                        Text(verbatim: code.payload).font(.system(size: 13)).lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                    }
                    .background(KP.keyFace.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
                    .id(code.id)
                }
                HStack(spacing: 8) {
                    Button { session.copyContent(code.id) } label: {
                        Label(session.feedback ?? (domain == nil ? "复制内容" : "复制链接"),
                              systemImage: session.feedback == "已复制" ? "checkmark" : "doc.on.doc")
                            .frame(maxWidth: .infinity).frame(height: 33)
                            .background(KP.keyFace, in: Capsule())
                            .contentShape(Capsule())
                    }.buttonStyle(.plain)
                    if domain != nil {
                        Button { session.openWeb(code.id) } label: {
                            Label("用默认浏览器打开", systemImage: "arrow.up.right.square")
                        }.buttonStyle(KPPrimaryButtonStyle()).fixedSize()
                    }
                }.font(.system(size: 13, weight: .medium)).lineLimit(1)
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(KP.card.opacity(0.94), in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .background(KPGlass(radius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.8).allowsHitTesting(false))
        }
    }
}

@MainActor
final class QRPreviewSurface: NSView {
    let image: CGImage
    let session: QRPreviewSession
    private var card: NSHostingView<QRInfoCard>?
    private var zoom: CGFloat?
    private var pan = CGPoint.zero
    private var down: (point: CGPoint, pan: CGPoint)?
    private var dragged = false
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(frame: CGRect, image: CGImage, session: QRPreviewSession) {
        self.image = image
        self.session = session
        super.init(frame: frame)
        session.onLayout = { [weak self] in self?.placeCard() }
        setAccessibilityLabel("二维码截图，点按图中的二维码查看内容")
        setAccessibilityRole(.group)
        setAccessibilityCustomActions(session.codes.enumerated().map { offset, code in
            NSAccessibilityCustomAction(name: "查看二维码 \(offset + 1)") { [weak session] in
                session?.select(code)
                return true
            }
        })
    }

    required init?(coder: NSCoder) { fatalError() }

    var map: QRViewport {
        QRViewport(pixels: CGSize(width: image.width, height: image.height),
                   size: bounds.size, density: window?.backingScaleFactor ?? 1, scale: zoom, pan: pan)
    }

    private func placeCard() {
        guard let code = session.selected else {
            card?.removeFromSuperview()
            card = nil
            window?.invalidateCursorRects(for: self)
            return
        }
        let host = card ?? NSHostingView(rootView: QRInfoCard(session: session))
        let web = code.domain != nil
        let textHeight = (code.payload as NSString).boundingRect(
            with: CGSize(width: 230, height: 100), options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: 13)]).height
        let block = min(107, 20 + ceil(max(20, textHeight * 1.2)))
        let height: CGFloat = web ? (session.expanded ? 132 + block : 132) : 104 + block
        let rect = map.placement(for: code, among: session.codes, card: CGSize(width: 344, height: height))
        host.sizingOptions = []
        host.frame = rect
        if host.superview == nil {
            host.wantsLayer = true
            host.layer?.masksToBounds = false
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
            shadow.shadowBlurRadius = 18
            shadow.shadowOffset = CGSize(width: 0, height: -4)
            host.shadow = shadow
            addSubview(host)
            card = host
        }
        window?.invalidateCursorRects(for: self)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(KP.canvas).setFill()
        dirtyRect.fill()
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let frame = map.frame
        ctx.saveGState()
        ctx.translateBy(x: frame.minX, y: frame.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = map.scale >= 1 ? .none : .high
        ctx.draw(image, in: CGRect(origin: .zero, size: frame.size))
        ctx.restoreGState()
    }

    override func resetCursorRects() {
        let layout = map
        if layout.frame.width > bounds.width || layout.frame.height > bounds.height {
            addCursorRect(bounds, cursor: .openHand)
        }
        for code in session.codes {
            let area = layout.project(code.bounds).intersection(bounds)
            if !area.isEmpty { addCursorRect(area, cursor: .pointingHand) }
        }
        if let card { addCursorRect(card.frame, cursor: .arrow) }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if !newSize.equalTo(.zero) { refresh() }
    }

    private func refresh() {
        pan = map.pan
        if let selection = session.selected, !map.project(selection.bounds).intersects(bounds) {
            session.select(nil)
        } else { placeCard() }
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        down = (point, pan)
        dragged = false
        if map.hit(point, codes: session.codes) == nil { session.select(nil) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down else { return }
        let point = convert(event.locationInWindow, from: nil)
        let dx = point.x - down.point.x, dy = point.y - down.point.y
        guard dragged || hypot(dx, dy) > 3 else { return }
        dragged = true
        pan = CGPoint(x: down.pan.x + dx, y: down.pan.y + dy)
        refresh()
    }

    override func mouseUp(with event: NSEvent) {
        defer { down = nil }
        guard let down, !dragged, let start = map.hit(down.point, codes: session.codes) else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let end = map.hit(point, codes: session.codes), end.id == start.id { session.select(end) }
    }

    private func zoom(by factor: CGFloat, at point: CGPoint) {
        let next = map.zoomed(by: factor, around: point)
        zoom = next.scale
        pan = next.pan
        refresh()
    }

    override func magnify(with event: NSEvent) {
        zoom(by: 1 + event.magnification, at: convert(event.locationInWindow, from: nil))
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            zoom(by: pow(1.03, event.scrollingDeltaY), at: convert(event.locationInWindow, from: nil))
            return
        }
        let gain: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 15
        pan.x += gain * event.scrollingDeltaX
        pan.y += gain * event.scrollingDeltaY
        refresh()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else { return super.performKeyEquivalent(with: event) }
        let pivot = CGPoint(x: bounds.midX, y: bounds.midY)
        switch event.charactersIgnoringModifiers {
        case "+", "=": zoom(by: 1.25, at: pivot)
        case "-": zoom(by: 0.8, at: pivot)
        case "0": zoom = nil; pan = .zero; refresh()
        case "w": window?.performClose(nil)
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    override func cancelOperation(_ sender: Any?) {
        if session.selected != nil { session.select(nil) }
        else { window?.performClose(nil) }
    }
}

@MainActor
final class QRPreviewController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var onClose: (() -> Void)?
    private let present: @MainActor (NSWindow) -> Void
    var isVisible: Bool { window?.isVisible == true }

    init(present: @escaping @MainActor (NSWindow) -> Void = { panel in
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }) {
        self.present = present
    }

    func show(image: CGImage, codes: [ShotQRCode], copy: @escaping (String) -> Bool,
              onClose: (() -> Void)? = nil) {
        close()
        guard !codes.isEmpty else { return }
        let frame = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }?.visibleFrame
            ?? NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1100, height: 760)
        let size = CGSize(width: min(1024, frame.width - 32), height: min(730, frame.height - 64))
        let content = CGRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2 - 12,
                             width: size.width, height: size.height)
        let panel = NSWindow(contentRect: content, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
        panel.title = "二维码预览"
        panel.titlebarSeparatorStyle = .none
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.contentMinSize = CGSize(width: 390, height: 300)
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let session = QRPreviewSession(codes: codes, copy: copy, open: Self.openWeb)
        let surface = QRPreviewSurface(frame: CGRect(origin: .zero, size: size), image: image, session: session)
        panel.contentView = surface
        panel.delegate = self
        window = panel
        self.onClose = onClose
        present(panel)
        panel.makeFirstResponder(surface)
    }

    func close() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow, closed === window else { return }
        let finish = onClose
        onClose = nil
        (closed.contentView as? QRPreviewSurface)?.session.select(nil)
        closed.contentView = nil
        closed.delegate = nil
        window = nil
        finish?()
    }

    private static func openWeb(_ url: URL, completion: @escaping (Bool) -> Void) {
        // Resolve the default browser for the scheme, not an app registered
        // for a particular universal link. Lookup itself never visits a site.
        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let generic = URL(string: "\(scheme)://example.invalid"),
              let browser = NSWorkspace.shared.urlForApplication(toOpen: generic) else {
            completion(false)
            return
        }
        NSWorkspace.shared.open([url], withApplicationAt: browser, configuration: .init()) { _, error in
            DispatchQueue.main.async { completion(error == nil) }
        }
    }
}
