import SwiftUI

enum EditorMaskMode: String, CaseIterable {
    case solid = "不透明遮盖", mosaic = "马赛克", blur = "模糊"

    init?(kind: EditorMark.Kind) {
        switch kind {
        case .solid: self = .solid
        case .mosaic: self = .mosaic
        case .blur: self = .blur
        default: return nil
        }
    }
}

struct EditorBrush {
    var tool: EditorTool = .rect
    var ink: EditorInk = .red
    var coverInk: EditorInk = .black
    var width: CGFloat = 3
    var fontSize: CGFloat = 22
    var textBorder = false
    var maskMode: EditorMaskMode = .solid
    var block: CGFloat = 14
    var blurRadius: CGFloat = 9
    var numberSize: CGFloat = 28
    var magnification: CGFloat = 2
    var highlighterInk: EditorInk = .yellow
    var highlightInk: EditorInk = .yellow
    var highlighterWidth: CGFloat = 18
    var highlighterOpacity: CGFloat = 0.42
    var highlightOpacity: CGFloat = 0.45
    var highlightStyle: EditorHighlightStyle = .spotlight

    func mark(at point: CGPoint, scale: CGFloat, number: Int = 1) -> EditorMark? {
        let kind: EditorMark.Kind
        let color = tool == .mask ? coverInk : ink
        var value = width
        switch tool {
        case .arrow: kind = .arrow
        case .rect: kind = .rect
        case .filledRect: kind = .filledRect
        case .ellipse: kind = .ellipse
        case .line: kind = .line
        case .pen: kind = .pen([])
        case .highlighter:
            return EditorMark(kind: .highlighter([]), a: point, b: point, ink: highlighterInk,
                              weight: highlighterWidth * scale, highlightOpacity: highlighterOpacity)
        case .highlight:
            return EditorMark(kind: .highlight, a: point, b: point, ink: highlightInk, weight: 1,
                              highlightStyle: highlightStyle, highlightOpacity: highlightOpacity)
        case .magnifier:
            kind = .magnifier(EditorMagnifier(origin: point, factor: magnification))
            value = 1.25
        case .number:
            kind = .number(number)
            value = numberSize
        case .mask:
            switch maskMode {
            case .solid: kind = .solid; value = 1
            case .mosaic: kind = .mosaic; value = block
            case .blur: kind = .blur; value = blurRadius
            }
        case .text:
            kind = .text("")
            value = fontSize
        case .select, .crop: return nil
        }
        return EditorMark(kind: kind, a: point, b: point, ink: color, weight: value * scale,
                          textBorder: tool == .text && textBorder)
    }
}

struct EditorCanvas: NSViewRepresentable {
    @Binding var document: EditorDocument
    @Binding var selected: UUID?
    var brush: EditorBrush
    var preview: EditorDocument.PreviewOverlay?
    var zoom: Binding<CGFloat?> = .constant(nil)
    var fit: CGFloat = 1
    var displayScale: CGFloat = 1
    var backgroundPanelOpen = false
    var textDraft: Binding<EditorMark?> = .constant(nil)
    var finishText: (Bool) -> Void = { _ in }
    var colorPicking: Binding<Bool> = .constant(false)
    var didPickColor: (String?) -> Void = { _ in }
    let editText: (EditorMark) -> Void

    func makeNSView(context: Context) -> EditorViewport {
        EditorViewport(frame: .zero)
    }

    func updateNSView(_ view: EditorViewport, context: Context) {
        view.update(self)
    }

    static func dismantleNSView(_ nsView: EditorViewport, coordinator: ()) {
        nsView.surface.stage = nil
        nsView.surface.syncInlineText()
        nsView.surface.syncColorPicking()
    }
}

final class EditorSurface: NSView {
    var stage: EditorCanvas?
    var inlineText: EditorInlineText?
    var colorTracking: NSTrackingArea?
    let colorSampler = EditorColorSampler()
    let colorLoupe = EditorColorLoupe()
    private var start: CGPoint?
    var isDraggingMark: Bool { start != nil }
    private var current: CGPoint?
    private var moving: EditorMark?
    private var movingInset = false
    private var handle: Int?
    private var inlineResizeFrame: CGRect?
    private var penSamples: [CGPoint] = []
    private var straightHighlight = false

    override var acceptsFirstResponder: Bool { true }

    private var viewport: EditorViewport? { enclosingScrollView as? EditorViewport }
    private var pointerTracking: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard pointerTracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.cursorUpdate, .mouseMoved, .inVisibleRect, .activeInKeyWindow],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        pointerTracking = area
    }

    // AppKit coordinates for the editable pixels inside the decorative frame.
    var contentFrame: CGRect {
        guard let plan = stage?.document.layout, plan.size.width > 0, plan.size.height > 0 else { return bounds }
        return plan.content.applying(CGAffineTransform(scaleX: bounds.width / plan.size.width,
                                                     y: bounds.height / plan.size.height))
    }

    private func location(_ p: CGPoint, in crop: CGRect, frame: CGRect) -> CGPoint {
        return CGPoint(x: crop.minX + crop.width * min(1, max(0, (p.x - frame.minX) / max(0.001, frame.width))),
                       y: crop.minY + crop.height * min(1, max(0, (p.y - frame.minY) / max(0.001, frame.height))))
    }

    // Only callout destinations and their redactions can extend into
    // the background. All source selections still use the screenshot.
    private func dragPoint(_ point: CGPoint, stage: EditorCanvas) -> CGPoint {
        let mask = moving?.isMask ?? (stage.brush.tool == .mask)
        if movingInset || (mask && stage.document.state.hasCanvasOverlays) {
            return location(point, in: stage.document.canvas, frame: bounds)
        }
        return location(point, in: stage.document.state.crop, frame: contentFrame)
    }

    // Resolve hover and mouse-down identically. Blank areas inside hollow
    // shapes remain available for new annotations even when a mark is selected.
    private func target(at point: CGPoint, stage: EditorCanvas,
                        modifiers: NSEvent.ModifierFlags) -> (mark: EditorMark, handle: Int?)? {
        guard stage.brush.tool != .crop, !stage.colorPicking.wrappedValue,
              stage.textDraft.wrappedValue == nil else { return nil }
        // Allow drawing on top of an existing filled object without moving it.
        if stage.brush.tool != .select, modifiers.contains(.option) { return nil }
        let frame = contentFrame
        guard !frame.isEmpty, bounds.insetBy(dx: -11, dy: -11).contains(point) else { return nil }
        let state = stage.document.state
        let selected = stage.selected
        // Drawing over text or redactions must not move them. Likewise,
        // starting a redaction on a highlight must still draw a mask.
        func canGrab(_ mark: EditorMark) -> Bool {
            switch stage.brush.tool {
            case .select: return true
            case .highlighter: return mark.isHighlighter
            case .highlight: return mark.kind == .highlight
            default: return !mark.isHighlighter && mark.kind != .highlight
            }
        }
        let active = state.marks.first { $0.id == selected && canGrab($0) }
        let selection = active.map { EditorSelection($0, crop: state.crop, frame: frame, canvas: bounds) }
        if let active, let handle = selection?.handle(at: point) { return (active, handle) }

        let pixel = location(point, in: stage.document.canvas, frame: bounds)
        let tolerance = 5 * state.crop.width / frame.width
        for mark in state.layers.reversed() where canGrab(mark) {
            if mark.id == selected, selection?.onOutline(point) == true { return (mark, nil) }
            // Starting a mask on a callout or magnifying an existing
            // redaction must not accidentally drag it out of place.
            if stage.brush.tool == .mask, mark.magnifier != nil, mark.contains(pixel, tolerance: tolerance) { return nil }
            if stage.brush.tool == .magnifier, mark.isMask { continue }
            guard frame.contains(point) || mark.magnifier != nil || (mark.isMask && state.hasCanvasOverlays)
            else { continue }
            // Inserted images are also drawing surfaces. In a drawing tool,
            // grab an unselected image by its edge to leave the middle usable.
            if mark.photo != nil, mark.id != selected, stage.brush.tool != .select,
               mark.bounds.insetBy(dx: tolerance, dy: tolerance).contains(pixel) { continue }
            guard mark.contains(pixel, tolerance: tolerance) else { continue }
            if mark.id != selected, mark.textBorder {
                let guide = EditorSelection(mark, crop: state.crop, frame: frame, canvas: bounds)
                return (mark, guide.handle(at: point))
            }
            return (mark, nil)
        }
        return nil
    }

    // The edge of an inline box can lie over the NSTextView, especially
    // near a crop boundary. Keep the middle available to the text system.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if let inlineText, inlineText.selection?.handle(at: convert(point, from: superview)) != nil {
            return self
        }
        return hit
    }

    func cursor(at point: CGPoint, modifiers: NSEvent.ModifierFlags = []) -> NSCursor {
        guard let stage else { return .arrow }
        if stage.colorPicking.wrappedValue { return contentFrame.contains(point) ? .crosshair : .arrow }
        if stage.textDraft.wrappedValue != nil {
            if let selection = inlineText?.selection, let edge = handle ?? selection.handle(at: point) {
                return selection.cursor(for: edge)
            }
            return inlineText?.frame.contains(point) == true ? .iBeam : .arrow
        }
        if let viewport {
            if viewport.isPanning { return .closedHand }
            if viewport.spaceHeld { return .openHand }
        }
        if let moving {
            guard let handle else { return .closedHand }
            return EditorSelection(moving, crop: stage.document.state.crop, frame: contentFrame, canvas: bounds)
                .cursor(for: handle)
        }
        if start == nil, let target = target(at: point, stage: stage, modifiers: modifiers) {
            guard let handle = target.handle else { return .openHand }
            return EditorSelection(target.mark, crop: stage.document.state.crop, frame: contentFrame, canvas: bounds)
                .cursor(for: handle)
        }
        if stage.brush.tool == .mask, bounds.contains(point),
           stage.document.state.hasCanvasOverlays { return .crosshair }
        guard contentFrame.contains(point) else { return .arrow }
        switch stage.brush.tool {
        case .select: return viewport?.canPan == true ? .openHand : .arrow
        case .text: return .iBeam
        default: return .crosshair
        }
    }

    func refreshCursor(at windowPoint: CGPoint? = nil) {
        guard let window, window.isKeyWindow else { return }
        let point = convert(windowPoint ?? window.mouseLocationOutsideOfEventStream, from: nil)
        guard isDraggingMark || viewport?.isPanning == true || visibleRect.contains(point) else { return }
        cursor(at: point, modifiers: NSEvent.modifierFlags).set()
    }

    override func flagsChanged(with event: NSEvent) {
        refreshCursor()
        super.flagsChanged(with: event)
    }

    override func cursorUpdate(with event: NSEvent) {
        refreshCursor(at: event.locationInWindow)
    }

    private func pending(_ stage: EditorCanvas) -> EditorMark? {
        guard let start, let current else { return nil }
        if var next = moving {
            if case .text = next.kind, let handle {
                let delta = CGPoint(x: current.x - start.x, y: current.y - start.y)
                return next.resizedText(from: inlineResizeFrame ?? next.bounds, handle: handle,
                                        delta: delta, in: stage.document.state.crop)
            }
            let dx = (current.x - start.x).rounded()
            let dy = (current.y - start.y).rounded()
            if var lens = next.magnifier {
                let crop = stage.document.state.crop
                let canvas = stage.document.canvas
                if movingInset {
                    lens.origin.x += dx
                    lens.origin.y += dy
                } else if let handle {
                    let box = next.bounds
                    let left = handle == 0 || handle == 2
                    let bottom = handle == 0 || handle == 3
                    let x0 = left ? min(box.minX + dx, box.maxX - 1) : box.minX
                    let x1 = left ? box.maxX : max(box.maxX + dx, box.minX + 1)
                    let y0 = bottom ? min(box.minY + dy, box.maxY - 1) : box.minY
                    let y1 = bottom ? box.maxY : max(box.maxY + dy, box.minY + 1)
                    next.setFrame(CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0).intersection(crop))
                } else {
                    let proposed = next.bounds.offsetBy(dx: dx, dy: dy)
                    next.setFrame(CGRect(origin: EditorMagnifier.confined(proposed, to: crop), size: proposed.size))
                }
                lens.fit(source: next.bounds, in: canvas)
                next.kind = .magnifier(lens)
                return next
            }
            if let photo = next.photo {
                let crop = stage.document.state.crop
                let box = next.bounds
                if let handle {
                    next.setFrame(photo.resized(from: box, handle: handle, delta: CGPoint(x: dx, y: dy), in: crop))
                } else {
                    next.move(by: CGPoint(x: min(max(dx, crop.minX - box.minX), crop.maxX - box.maxX),
                                          y: min(max(dy, crop.minY - box.minY), crop.maxY - box.maxY)))
                }
                return next
            }
            switch handle {
            case 0: next.a.x += dx; next.a.y += dy
            case 1: next.b.x += dx; next.b.y += dy
            case 2: next.a.x += dx; next.b.y += dy
            case 3: next.b.x += dx; next.a.y += dy
            default: next.move(by: CGPoint(x: dx, y: dy))
            }
            if handle != nil {
                let size = next.bounds.size
                if hypot(size.width, size.height) < 1 ||
                    (next.kind != .arrow && next.kind != .line && min(size.width, size.height) < 1) { return moving }
            }
            return next
        }
        if stage.brush.tool == .number {
            let crop = stage.document.state.crop
            let diameter = min(stage.brush.numberSize * stage.document.scale, crop.width, crop.height)
            let center = CGPoint(x: min(crop.maxX - diameter / 2, max(crop.minX + diameter / 2, current.x)),
                                 y: min(crop.maxY - diameter / 2, max(crop.minY + diameter / 2, current.y)))
            var number = stage.brush.mark(at: center, scale: stage.document.scale,
                                         number: stage.document.state.nextNumber)
            number?.weight = diameter
            return number
        }
        guard var mark = stage.brush.mark(at: start, scale: stage.document.scale) else { return nil }
        if stage.brush.tool == .pen { mark.kind = .pen(penSamples) }
        if stage.brush.tool == .highlighter { mark.kind = .highlighter(penSamples) }
        mark.b = current
        if mark.magnifier != nil {
            let source = mark.bounds.intersection(stage.document.state.crop)
            guard !source.isEmpty else { return nil }
            mark.setFrame(source)
            let marks = stage.document.state.marks
            let occupied = marks.compactMap(\.magnifiedFrame)
                + marks.filter { $0.magnifier != nil || $0.isMask }.map(\.bounds)
            mark.kind = .magnifier(.placed(around: source, factor: stage.brush.magnification,
                                           canvas: stage.document.canvas, gap: 18 * stage.document.scale,
                                           avoiding: occupied))
        }
        return mark
    }

    override func mouseEntered(with event: NSEvent) {
        guard colorTracking != nil else { super.mouseEntered(with: event); return }
        showColorPreview(at: event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        refreshCursor(at: event.locationInWindow)
        if colorTracking != nil { showColorPreview(at: event.locationInWindow) }
    }

    override func mouseExited(with event: NSEvent) {
        guard colorTracking != nil else { super.mouseExited(with: event); return }
        colorLoupe.hide()
    }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2, viewport?.beginPan(event) == true else {
            super.otherMouseDown(with: event)
            return
        }
        window?.makeFirstResponder(self)
    }

    override func otherMouseDragged(with event: NSEvent) {
        guard event.buttonNumber == 2, let viewport, viewport.isPanning else {
            super.otherMouseDragged(with: event)
            return
        }
        viewport.dragPan(event)
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2, let viewport, viewport.isPanning else {
            super.otherMouseUp(with: event)
            return
        }
        viewport.endPan(event)
    }

    override func mouseDown(with event: NSEvent) {
        guard let stage, viewport?.isPanning != true else { return }
        if stage.colorPicking.wrappedValue {
            pickColor(at: event.locationInWindow)
            return
        }
        let crop = stage.document.state.crop
        let hit = convert(event.locationInWindow, from: nil)
        if let draft = stage.textDraft.wrappedValue {
            if let box = inlineText, let edge = box.selection?.handle(at: hit) {
                resetDrag()
                start = location(hit, in: crop, frame: contentFrame)
                current = start
                moving = draft
                handle = edge
                inlineResizeFrame = box.sourceFrame
                refreshCursor(at: event.locationInWindow)
                return
            }
            finishInlineText(true)
            return
        }
        window?.makeFirstResponder(self)
        resetDrag()
        defer { refreshCursor(at: event.locationInWindow) }
        if let viewport, viewport.spaceHeld {
            viewport.beginPan(event)
            return
        }
        let p = location(hit, in: crop, frame: contentFrame)
        if let target = target(at: hit, stage: stage, modifiers: event.modifierFlags) {
            stage.selected = target.mark.id
            if event.clickCount == 2, case .text = target.mark.kind {
                stage.editText(target.mark)
                return
            }
            moving = target.mark
            handle = target.handle
            if handle == nil, let inset = target.mark.magnifiedFrame {
                let pixel = location(hit, in: stage.document.canvas, frame: bounds)
                let tolerance = 5 * crop.width / contentFrame.width
                movingInset = inset.insetBy(dx: -tolerance, dy: -tolerance).contains(pixel)
            }
        } else {
            stage.selected = nil
            if stage.brush.tool == .select {
                viewport?.beginPan(event)
                return
            }
            let maskInMargin = stage.brush.tool == .mask && bounds.contains(hit) &&
                stage.document.state.hasCanvasOverlays
            guard contentFrame.contains(hit) || maskInMargin else { return }
            if stage.brush.tool == .text, let mark = stage.brush.mark(at: p, scale: stage.document.scale) {
                stage.editText(mark)
                return
            }
        }
        straightHighlight = moving == nil && stage.brush.tool == .highlighter && event.modifierFlags.contains(.shift)
        start = dragPoint(hit, stage: stage)
        current = start
    }

    override func mouseDragged(with event: NSEvent) {
        if let viewport, viewport.isPanning { viewport.dragPan(event); return }
        guard let stage, start != nil else { return }
        if window != nil { autoscroll(with: event) }
        let point = convert(event.locationInWindow, from: nil)
        advance(to: dragPoint(point, stage: stage), tool: stage.brush.tool)
        if inlineResizeFrame != nil { updateDraftSize(stage) }
        refreshCursor(at: event.locationInWindow)
        needsDisplay = true
    }

    private func updateDraftSize(_ stage: EditorCanvas) {
        guard let draft = stage.textDraft.wrappedValue, draft.id == moving?.id,
              let resized = pending(stage), resized != draft else { return }
        stage.textDraft.wrappedValue = resized
        syncInlineText()
    }

    private func advance(to point: CGPoint, tool: EditorTool) {
        if straightHighlight, let start {
            current = abs(point.x - start.x) >= abs(point.y - start.y)
                ? CGPoint(x: point.x, y: start.y) : CGPoint(x: start.x, y: point.y)
            return
        }
        if moving == nil, tool == .pen || tool == .highlighter, let previous = current,
           previous != (penSamples.last ?? start), previous != point {
            penSamples.append(previous)
        }
        current = point
    }

    override func mouseUp(with event: NSEvent) {
        if let viewport, viewport.isPanning { viewport.endPan(event); return }
        defer {
            resetDrag()
            if window?.isKeyWindow == true, !visibleRect.contains(convert(event.locationInWindow, from: nil)) {
                NSCursor.arrow.set()
            } else {
                refreshCursor(at: event.locationInWindow)
            }
        }
        guard let stage, let start else { return }
        let p = dragPoint(convert(event.locationInWindow, from: nil), stage: stage)
        advance(to: p, tool: stage.brush.tool)
        if inlineResizeFrame != nil {
            updateDraftSize(stage)
            return
        }
        if let moving {
            if let mark = pending(stage), mark != moving { stage.document.put(mark) }
            return
        }
        let dx = p.x - start.x
        let dy = p.y - start.y
        switch stage.brush.tool {
        case .crop:
            guard abs(dx) >= 1, abs(dy) >= 1 else { return }
            stage.document.crop(to: CGRect(x: start.x, y: start.y, width: dx, height: dy))
        case .select, .text:
            break
        default:
            guard let mark = pending(stage) else { return }
            switch mark.kind {
            case .number, .pen, .highlighter: break // A click places a badge or a round dot.
            case .arrow, .line: guard hypot(dx, dy) >= 1 else { return }
            default: guard abs(dx) >= 0.5, abs(dy) >= 0.5 else { return }
            }
            stage.document.put(mark)
            stage.selected = mark.id
        }
    }

    func resetDrag() {
        start = nil
        moving = nil
        movingInset = false
        handle = nil
        inlineResizeFrame = nil
        current = nil
        penSamples.removeAll()
        straightHighlight = false
        needsDisplay = true
    }

    override func keyUp(with event: NSEvent) {
        if viewport?.handlePanKey(event) != true { super.keyUp(with: event) }
    }

    override func keyDown(with event: NSEvent) {
        if viewport?.handlePanKey(event) == true { return }
        guard let stage else { return }
        if stage.colorPicking.wrappedValue, event.keyCode == 53 {
            stopColorPicking()
        } else if event.keyCode == 53, start != nil {
            resetDrag()
        } else if [51, 117].contains(event.keyCode), let id = stage.selected {
            resetDrag()
            stage.document.delete(id: id)
            stage.selected = nil
        } else if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "z" {
            resetDrag()
            stage.selected = nil
            if event.modifierFlags.contains(.shift) { stage.document.redo() }
            else { stage.document.undo() }
        } else {
            super.keyDown(with: event)
        }
        refreshCursor()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let stage, let ctx = NSGraphicsContext.current?.cgContext else { return }
        var state = stage.document.state
        // Existing text is rendered by the live text view until committed.
        if let draft = stage.textDraft.wrappedValue {
            state.marks.removeAll { $0.id == draft.id }
        }
        let size = stage.document.layout.size
        let frame = contentFrame
        let sx = bounds.width / size.width, sy = bounds.height / size.height
        guard sx > 0, sy > 0 else { return }
        if inlineResizeFrame == nil, let mark = pending(stage) { state.put(mark) }
        ctx.saveGState()
        ctx.scaleBy(x: sx, y: sy)
        // Compare in device pixels, not AppKit points. Retina at 100%
        // already maps each image pixel exactly to a display pixel.
        let device = ctx.convertToDeviceSpace(CGSize(width: 1, height: 1))
        ctx.interpolationQuality = min(abs(device.width), abs(device.height)) >= 1 ? .none : .high
        stage.document.draw(in: ctx, state: state, preview: stage.preview)
        ctx.restoreGState()

        guard !stage.colorPicking.wrappedValue else { return }
        func screen(_ rect: CGRect) -> CGRect {
            CGRect(x: frame.minX + (rect.minX - state.crop.minX) * sx, y: frame.minY + (rect.minY - state.crop.minY) * sy,
                   width: rect.width * sx, height: rect.height * sy)
        }

        if stage.brush.tool == .crop, let start, let current {
            let proposed = CGRect(x: start.x, y: start.y, width: current.x - start.x,
                                  height: current.y - start.y).standardized.integral
            let box = screen(proposed)
            ctx.addRects([bounds, box])
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.45).cgColor)
            ctx.fillPath(using: .evenOdd)
            cropOutline(box, in: ctx)
            let caption = "\(Int(proposed.width)) × \(Int(proposed.height))" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white
            ]
            let size = caption.size(withAttributes: attributes)
            let origin = CGPoint(x: max(6, min(bounds.maxX - size.width - 6, box.minX + 8)),
                                 y: max(4, min(bounds.maxY - size.height - 4, box.maxY + 8)))
            NSColor.black.withAlphaComponent(0.8).setFill()
            NSBezierPath(roundedRect: CGRect(origin: origin, size: size).insetBy(dx: -5, dy: -3),
                         xRadius: 5, yRadius: 5).fill()
            caption.draw(at: origin, withAttributes: attributes)
        } else if stage.textDraft.wrappedValue != nil {
            inlineText?.selection?.draw(in: ctx)
        } else if stage.brush.tool != .crop,
                  let mark = state.marks.first(where: { $0.id == stage.selected }) {
            EditorSelection(mark, crop: state.crop, frame: frame, canvas: bounds).draw(in: ctx)
        }
    }

    private func cropOutline(_ box: CGRect, in ctx: CGContext) {
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.stroke(box, width: 1.5)
        ctx.setLineDash(phase: 0, lengths: [4, 3])
        ctx.setStrokeColor(NSColor.black.cgColor)
        ctx.stroke(box, width: 1)
        ctx.restoreGState()
    }
}
