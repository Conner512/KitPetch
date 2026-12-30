import SwiftUI

/// All viewport and editing state belongs to a single pair of screenshots.
@MainActor final class ComparisonWorkspace: ObservableObject {
    enum Side: CaseIterable {
        case history, current

        var other: Self { self == .history ? .current : .history }
    }

    // Side identifies a source, never a screen position. Keep all alignment,
    // annotation and undo state in the original coordinate spaces.
    struct Order {
        let left: Side
        var right: Side { left.other }
        private let chronological: Bool

        init(reference: Date? = nil, current: Date? = nil,
             referenceID: UUID? = nil, currentID: UUID? = nil) {
            if let reference, let current, reference != current,
               reference > .distantPast, reference < .distantFuture,
               current > .distantPast, current < .distantFuture {
                chronological = true
                left = current > reference ? .current : .history
            } else {
                // A manual drop has no reliable capture time. For tied cached
                // captures the same pair must still read consistently both ways.
                chronological = false
                if let referenceID, let currentID {
                    left = currentID.uuidString < referenceID.uuidString ? .current : .history
                } else {
                    left = .history
                }
            }
        }

        func title(_ side: Side) -> String {
            if chronological { return side == left ? "变更后" : "变更前" }
            return side == .current ? "当前" : "参考"
        }
    }

    enum Tool: String, CaseIterable {
        case move = "移动", rectangle = "矩形", ellipse = "圆形", arrow = "箭头", text = "文字"
        case mosaic = "马赛克", cover = "实色遮挡"

        var editor: EditorTool {
            switch self {
            case .move: .select
            case .rectangle: .rect
            case .ellipse: .ellipse
            case .arrow: .arrow
            case .text: .text
            case .mosaic, .cover: .mask
            }
        }

        var symbol: String {
            switch self {
            case .move: "hand.draw"
            case .cover: "rectangle.fill"
            default: editor.symbol
            }
        }

        var help: String {
            switch self {
            case .move: "拖动查看截图，点按标注可移动或调整"
            case .mosaic: "马赛克。敏感信息请使用实色遮挡"
            case .cover: "实色遮挡。导出后无法移除"
            default: rawValue
            }
        }
    }

    struct Camera: Equatable {
        // nil denotes the pair's initial fit. Relative travel is limited to
        // [-1, 1] on each axis and maps to each pane's own scrollable range.
        var zoom: CGFloat?
        var travel = CGPoint.zero
    }

    // A switch of candidate may retain annotations, never source images.
    struct Marks {
        var history: [EditorMark]
        var current: [EditorMark]
    }

    var marks: Marks? {
        let marks = Marks(history: history.document.state.marks, current: current.document.state.marks)
        return marks.history.isEmpty && marks.current.isEmpty ? nil : marks
    }

    private struct Pane {
        var document: EditorDocument
        var selected: UUID?
        var draft: EditorMark?
        var camera = Camera()

        init(_ image: CGImage) {
            let size = CGSize(width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2)
            document = EditorDocument(image: StillFormat.image(image, logicalSize: size))
        }
    }

    let manual: Bool
    let order: Order
    func title(_ side: Side) -> String { order.title(side) }

    // Registered panes share a single focus in the current image's top-left
    // pixel coordinates. Document and annotation coordinates never change.
    let alignment: ComparisonAlignment?
    private struct LinkedView {
        var center: CGPoint?
        var zoom: CGFloat?
    }
    @Published private var linkedView = LinkedView()
    private var registration: ComparisonAlignment? { linked ? alignment : nil }

    @Published private var history: Pane
    @Published private var current: Pane
    @Published private(set) var active = Side.history
    @Published private(set) var linked = true
    @Published private(set) var tool = Tool.move
    @Published private var brushInk = EditorInk.red

    enum DifferenceState {
        case off, computing, ready(ComparisonDifference), failed
    }

    let differenceRegion: ComparisonDifference.Region?
    @Published private(set) var difference = DifferenceState.off
    private var differenceTask: Task<Void, Never>?
    private var cachedDifference: ComparisonDifference?

    deinit { differenceTask?.cancel() }

    func toggleDifference() {
        switch difference {
        case .ready, .computing:
            differenceTask?.cancel()
            differenceTask = nil
            difference = .off
        case .off, .failed:
            guard let region = differenceRegion, let a = current.document.original,
                  let b = history.document.original else { return }
            if let cachedDifference { difference = .ready(cachedDifference); return }
            difference = .computing
            differenceTask = Task.detached(priority: .userInitiated) { [weak self] in
                let result = ComparisonDifference(current: a, history: b, region: region)
                await self?.finishDifference(result)
            }
        }
    }

    private func finishDifference(_ result: ComparisonDifference?) {
        guard !Task.isCancelled else { return }
        differenceTask = nil
        cachedDifference = result
        difference = result.map(DifferenceState.ready) ?? .failed
    }

    func preview(_ side: Side) -> EditorDocument.PreviewOverlay? {
        guard case let .ready(result) = difference, let mask = result.mask else { return nil }
        let rect = side == .current ? result.region.current : result.region.history
        let frame = CGRect(x: rect.minX, y: document(side).state.crop.height - rect.maxY,
                           width: rect.width, height: rect.height)
        return EditorDocument.PreviewOverlay(image: mask, frame: frame)
    }

    private var activeMark: EditorMark? {
        let pane = self[active]
        if let draft = pane.draft { return draft }
        guard let id = pane.selected else { return nil }
        return pane.document.state.marks.first { $0.id == id }
    }

    var canChangeInk: Bool {
        if let mark = activeMark { return EditorMaskMode(kind: mark.kind) == nil }
        return tool != .cover && tool != .mosaic
    }

    /// A selected annotation takes precedence over the next stroke. Change
    /// a live text draft in place, keeping the entire edit as one undo step.
    var ink: EditorInk {
        get { activeMark?.ink ?? (canChangeInk ? brushInk : .black) }
        set {
            guard canChangeInk else { return }
            if brushInk != newValue { brushInk = newValue }
            guard var mark = activeMark, mark.ink != newValue else { return }
            mark.ink = newValue
            if self[active].draft != nil { self[active].draft = mark }
            else { self[active].document.put(mark) }
        }
    }

    init(old: CGImage, current: CGImage, marks: Marks? = nil, manual: Bool = false,
         alignment: ComparisonAlignment? = nil, order: Order = Order()) {
        self.manual = manual
        self.order = order
        active = order.left
        if let alignment, alignment.scale.isFinite, alignment.scale > 0,
           alignment.offset.x.isFinite, alignment.offset.y.isFinite,
           let region = ComparisonRegion(current: CGSize(width: current.width, height: current.height),
                                         old: CGSize(width: old.width, height: old.height), alignment: alignment) {
            self.alignment = ComparisonAlignment(scale: alignment.scale, offset: alignment.offset, overlap: region.overlap)
        } else {
            self.alignment = nil
        }
        differenceRegion = ComparisonDifference.Region(current: CGSize(width: current.width, height: current.height),
                                                        history: CGSize(width: old.width, height: old.height),
                                                        alignment: alignment)
        history = Pane(old)
        self.current = Pane(current)
        if let marks {
            for mark in marks.history { history.document.put(mark) }
            for mark in marks.current { self.current.document.put(mark) }
            if marks.history.isEmpty != marks.current.isEmpty { active = marks.current.isEmpty ? .history : .current }
        }
    }

    private subscript(_ side: Side) -> Pane {
        get { side == .history ? history : current }
        set {
            if side == .history { history = newValue }
            else { current = newValue }
        }
    }

    func document(_ side: Side) -> EditorDocument { self[side].document }
    func camera(_ side: Side) -> Camera {
        guard let registration else { return self[side].camera }
        let ratio = side == .history ? registration.scale : 1
        return Camera(zoom: linkedView.zoom.map { $0 / ratio })
    }

    func setLinked(_ on: Bool) {
        guard linked != on else { return }
        if on && alignment == nil {
            self[active.other].camera = camera(active)
        } else {
            history.camera = Camera()
            current.camera = Camera()
            linkedView = LinkedView()
        }
        linked = on
    }

    func maximumZoom(_ side: Side) -> CGFloat {
        guard let registration else { return 8 }
        return 8 * min(1, side == .history ? 1 / registration.scale : registration.scale)
    }

    func fit(_ side: Side, size: CGSize, density: CGFloat) -> CGFloat {
        if let registration {
            let common = min(maximumZoom(.current), ComparisonProjection.fit(registration.overlap.size, size, density))
            return side == .history ? common / registration.scale : common
        }
        if alignment != nil {
            return ComparisonProjection.fit(document(side).state.crop.size, size, density)
        }
        let left = history.document.state.crop.size
        let right = current.document.state.crop.size
        return ComparisonProjection.fit(CGSize(width: max(left.width, right.width), height: max(left.height, right.height)),
                                        size, density)
    }

    private func focus(in overlap: CGRect) -> CGPoint {
        linkedView.center ?? CGPoint(x: overlap.midX, y: overlap.midY)
    }

    // Clamp once in shared coordinates. Clamping each original to its own
    // viewport would break the alignment as soon as the smaller image fits.
    private func moveFocus(_ point: CGPoint, in overlap: CGRect, zoom: CGFloat?) {
        let center = CGPoint(x: min(overlap.maxX, max(overlap.minX, point.x)),
                             y: min(overlap.maxY, max(overlap.minY, point.y)))
        linkedView = LinkedView(center: center, zoom: zoom)
    }

    private func range(_ side: Side, zoom: CGFloat, size: CGSize, density: CGFloat) -> CGPoint {
        let doc = document(side).state.crop
        let factor = zoom / max(1, density)
        return CGPoint(x: max(0, (doc.width * factor - size.width) / 2),
                       y: max(0, (doc.height * factor - size.height) / 2))
    }

    func projection(_ side: Side, size: CGSize, density: CGFloat) -> ComparisonProjection {
        let view = camera(side)
        let level = view.zoom ?? fit(side, size: size, density: density)
        if let registration {
            var center = focus(in: registration.overlap)
            if side == .history {
                center.x = center.x * registration.scale + registration.offset.x
                center.y = center.y * registration.scale + registration.offset.y
            }
            return ComparisonProjection(document: document(side).state.crop, size: size,
                                        scale: level / max(1, density), center: center)
        }
        let limit = range(side, zoom: level, size: size, density: density)
        return ComparisonProjection(document: document(side).state.crop, size: size, density: density, level: level,
                                    pan: CGPoint(x: view.travel.x * limit.x, y: view.travel.y * limit.y))
    }

    private func update(_ side: Side, _ next: Camera) {
        if active != side, !editingText { activate(side) }
        if self[side].camera != next { self[side].camera = next }
        if linked, self[side.other].camera != next { self[side.other].camera = next }
    }

    private func travel(_ pan: CGPoint, limit: CGPoint, fallback: CGPoint) -> CGPoint {
        CGPoint(x: limit.x > 0 ? min(1, max(-1, pan.x / limit.x)) : fallback.x,
                y: limit.y > 0 ? min(1, max(-1, pan.y / limit.y)) : fallback.y)
    }

    func pan(_ side: Side, by delta: CGPoint, size: CGSize, density: CGFloat) {
        guard delta.x.isFinite, delta.y.isFinite else { return }
        if let registration {
            if active != side, !editingText { activate(side) }
            let zoom = linkedView.zoom ?? fit(.current, size: size, density: density)
            let pixels = max(1, density) / zoom
            let center = focus(in: registration.overlap)
            moveFocus(CGPoint(x: center.x - delta.x * pixels, y: center.y + delta.y * pixels),
                      in: registration.overlap, zoom: linkedView.zoom)
            return
        }
        var next = camera(side)
        guard let zoom = next.zoom else { return }
        let limit = range(side, zoom: zoom, size: size, density: density)
        let pan = CGPoint(x: limit.x * next.travel.x + delta.x, y: limit.y * next.travel.y + delta.y)
        next.travel = travel(pan, limit: limit, fallback: next.travel)
        update(side, next)
    }

    func zoom(_ side: Side, to value: CGFloat?, size: CGSize, density: CGFloat, anchor: CGPoint? = nil) {
        guard let value else {
            if registration != nil { linkedView = LinkedView() }
            else { update(side, Camera()) }
            return
        }
        guard value.isFinite, value > 0 else { return }
        let minimum = min(0.05, fit(side, size: size, density: density))
        let level = min(maximumZoom(side), max(minimum, value))
        let offset = CGPoint(x: (anchor?.x ?? size.width / 2) - size.width / 2,
                             y: (anchor?.y ?? size.height / 2) - size.height / 2)
        if let registration {
            if active != side, !editingText { activate(side) }
            let prior = linkedView.zoom ?? fit(.current, size: size, density: density)
            let next = side == .history ? level * registration.scale : level
            let pixels = max(1, density) * (1 / prior - 1 / next)
            let center = focus(in: registration.overlap)
            moveFocus(CGPoint(x: center.x + offset.x * pixels, y: center.y - offset.y * pixels),
                      in: registration.overlap, zoom: next)
            return
        }
        let map = projection(side, size: size, density: density)
        let ratio = level / (map.scale * max(1, density))
        let pan = CGPoint(x: map.pan.x * ratio + offset.x * (1 - ratio),
                          y: map.pan.y * ratio + offset.y * (1 - ratio))
        let limit = range(side, zoom: level, size: size, density: density)
        update(side, Camera(zoom: level, travel: travel(pan, limit: limit, fallback: .zero)))
    }

    func choose(_ value: Tool) {
        commitText()
        clearSelection()
        tool = value
    }

    func clearSelection() {
        if history.selected != nil { history.selected = nil }
        if current.selected != nil { current.selected = nil }
    }

    func activate(_ side: Side) {
        finishText(side.other, commit: true)
        if self[side.other].selected != nil { self[side.other].selected = nil }
        if active != side { active = side }
    }

    func commitText() {
        for side in Side.allCases { finishText(side, commit: true) }
    }

    private func finishText(_ side: Side, commit: Bool) {
        guard var mark = self[side].draft else { return }
        self[side].draft = nil
        guard commit, let text = mark.label?.string,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        mark.fitLabel(in: document(side).state.crop)
        self[side].document.put(mark)
        self[side].selected = mark.id
    }

    var editingText: Bool { history.draft != nil || current.draft != nil }
    var canUndo: Bool { self[active].draft != nil || document(active).canUndo }
    var canRedo: Bool { document(active).canRedo }
    func undo() {
        if self[active].draft != nil { finishText(active, commit: false); return }
        clearSelection()
        self[active].document.undo()
    }
    func redo() {
        clearSelection()
        self[active].document.redo()
    }

    /// Reuse the editor's hit testing, text input, undo and source-pixel
    /// rendering without issuing a second capture or opening an editor window.
    func canvas(_ side: Side) -> EditorCanvas {
        let brush = EditorBrush(tool: tool.editor, ink: brushInk, maskMode: tool == .mosaic ? .mosaic : .solid)
        return EditorCanvas(document: Binding(get: { self.document(side) }, set: {
            self.activate(side)
            self[side].document = $0
        }), selected: Binding(get: { self[side].selected }, set: {
            self.activate(side)
            self[side].selected = $0
        }), brush: brush, preview: preview(side), textDraft: Binding(get: { self[side].draft }, set: { self[side].draft = $0 }),
        finishText: { self.finishText(side, commit: $0) }, editText: {
            self.activate(side)
            self[side].selected = nil
            self[side].draft = $0
        })
    }

    // A drag is still a preview until EditorSurface commits it on mouse-up.
    // Weak references avoid keeping a removed pane or its window alive.
    private let editors = NSHashTable<EditorSurface>.weakObjects()
    func observe(_ editor: EditorSurface) { editors.add(editor) }
    var drawing: Bool { editors.allObjects.contains { $0.isDraggingMark } }

    func snapshot() -> ComparisonOutput? {
        guard !drawing else { return nil }
        commitText()
        return ComparisonOutput(left: document(order.left), right: document(order.right))
    }

    func matches(_ output: ComparisonOutput) -> Bool {
        !drawing && !editingText &&
            document(order.left).state == output.left.state && document(order.right).state == output.right.state
    }

    func flattened() -> CGImage? { snapshot()?.flattened() }
}
