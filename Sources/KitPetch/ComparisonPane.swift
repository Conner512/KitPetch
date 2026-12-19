import SwiftUI

struct ComparisonPane: NSViewRepresentable {
    @ObservedObject var pair: ComparisonWorkspace
    let side: ComparisonWorkspace.Side
    let density: CGFloat

    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) { view.update(self) }

    static func dismantleNSView(_ view: Surface, coordinator: ()) {
        view.editor.stage = nil
        view.editor.syncInlineText()
        view.editor.resetDrag()
    }

    /// Keep the view that clips the document stationary. All displacement goes
    /// through the pair so a second scroll view cannot feed events back to it.
    final class Surface: NSView {
        let editor = EditorSurface()
        private var pane: ComparisonPane?
        private var drag: CGPoint?
        override var acceptsFirstResponder: Bool { true }

        override init(frame: NSRect) {
            super.init(frame: frame)
            clipsToBounds = true
            // Drawing into the viewport's layer avoids a full magnified backing
            // store for a long screenshot.
            canDrawSubviewsIntoLayer = true
            addSubview(editor)
        }
        required init?(coder: NSCoder) { fatalError() }

        func update(_ next: ComparisonPane) {
            if pane?.pair !== next.pair { next.pair.observe(editor) }
            let canvas = next.pair.canvas(next.side)
            if pane?.pair !== next.pair || editor.stage?.brush.tool != canvas.brush.tool ||
                editor.stage?.brush.maskMode != canvas.brush.maskMode {
                drag = nil
                editor.resetDrag()
            }
            pane = next
            editor.stage = canvas
            setAccessibilityLabel(next.pair.title(next.side) + "截图")
            position()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            position()
        }

        private func position() {
            guard let pane, !bounds.isEmpty else { return }
            let map = pane.pair.projection(pane.side, size: bounds.size, density: pane.density)
            if editor.frame != map.frame { editor.frame = map.frame }
            editor.syncInlineText()
            editor.needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }

        // Grab blank pixels to pan. Marks and the inline text field retain
        // the same drag handles, cursor and input behavior as the editor.
        override func hitTest(_ point: NSPoint) -> NSView? {
            let hit = super.hitTest(point)
            if hit === editor, pane?.pair.tool == .move, editor.inlineText == nil,
               editor.cursor(at: editor.convert(point, from: superview)) == .arrow {
                return self
            }
            return hit
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            if pane?.pair.tool == .move { addCursorRect(visibleRect, cursor: .openHand) }
        }

        override func mouseDown(with event: NSEvent) {
            guard let pane else { return }
            window?.makeFirstResponder(self)
            pane.pair.commitText()
            pane.pair.clearSelection()
            let point = convert(event.locationInWindow, from: nil)
            if event.clickCount == 2 {
                pane.pair.zoom(pane.side, to: pane.pair.camera(pane.side).zoom == nil ? 1 : nil,
                               size: bounds.size, density: pane.density, anchor: point)
                return
            }
            drag = point
            NSCursor.closedHand.set()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let pane, let previous = drag else { return }
            let point = convert(event.locationInWindow, from: nil)
            drag = point
            pane.pair.pan(pane.side, by: CGPoint(x: point.x - previous.x, y: point.y - previous.y),
                          size: bounds.size, density: pane.density)
        }

        override func mouseUp(with event: NSEvent) {
            drag = nil
            NSCursor.openHand.set()
        }

        override func scrollWheel(with event: NSEvent) {
            guard let pane, !editor.isDraggingMark else { return }
            let factor: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 16
            let delta = CGPoint(x: event.scrollingDeltaX * factor, y: -event.scrollingDeltaY * factor)
            pane.pair.pan(pane.side, by: delta, size: bounds.size, density: pane.density)
        }

        override func magnify(with event: NSEvent) {
            guard let pane, !editor.isDraggingMark else { return }
            let start = pane.pair.camera(pane.side).zoom ?? pane.pair.fit(pane.side, size: bounds.size, density: pane.density)
            let point = convert(event.locationInWindow, from: nil)
            pane.pair.zoom(pane.side, to: start * (1 + event.magnification),
                           size: bounds.size, density: pane.density, anchor: point)
        }
    }
}
