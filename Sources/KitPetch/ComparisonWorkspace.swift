import SwiftUI

/// All viewport and editing state belongs to a single pair of screenshots.
@MainActor final class ComparisonWorkspace: ObservableObject {
    enum Side: CaseIterable {
        case history, current

        var other: Self { self == .history ? .current : .history }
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
        let left = history.document.state.marks
        let right = current.document.state.marks
        return left.isEmpty && right.isEmpty ? nil : Marks(history: left, current: right)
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
    func title(_ side: Side) -> String {
        side == .current ? "当前" : (manual ? "参考" : "历史")
    }

    @Published private var history: Pane
    @Published private var current: Pane
    @Published private(set) var active = Side.history
    @Published private(set) var linked = true
    @Published private(set) var tool = Tool.move
    @Published private var brushInk = EditorInk.red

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

    init(old: CGImage, current: CGImage, marks: Marks? = nil, manual: Bool = false) {
        self.manual = manual
        history = Pane(old)
        self.current = Pane(current)
        if let marks {
            for mark in marks.history { history.document.put(mark) }
            for mark in marks.current { self.current.document.put(mark) }
            if !marks.current.isEmpty { active = .current }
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
    func camera(_ side: Side) -> Camera { self[side].camera }

    func setLinked(_ on: Bool) {
        guard linked != on else { return }
        if on {
            self[active.other].camera = camera(active)
        } else {
            // Recompute the original fit in each viewport at its current size.
            history.camera = Camera()
            current.camera = Camera()
        }
        linked = on
    }

    func fit(size: CGSize, density: CGFloat) -> CGFloat {
        let left = history.document.state.crop.size
        let right = current.document.state.crop.size
        return ComparisonProjection.fit(CGSize(width: max(left.width, right.width), height: max(left.height, right.height)),
                                        size, density)
    }

    private func range(_ side: Side, zoom: CGFloat, size: CGSize, density: CGFloat) -> CGPoint {
        let doc = document(side).state.crop
        let factor = zoom / max(1, density)
        return CGPoint(x: max(0, (doc.width * factor - size.width) / 2),
                       y: max(0, (doc.height * factor - size.height) / 2))
    }

    func projection(_ side: Side, size: CGSize, density: CGFloat) -> ComparisonProjection {
        let view = camera(side)
        let level = view.zoom ?? fit(size: size, density: density)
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
        var next = camera(side)
        guard let zoom = next.zoom else { return }
        let limit = range(side, zoom: zoom, size: size, density: density)
        let pan = CGPoint(x: limit.x * next.travel.x + delta.x, y: limit.y * next.travel.y + delta.y)
        next.travel = travel(pan, limit: limit, fallback: next.travel)
        update(side, next)
    }

    func zoom(_ side: Side, to value: CGFloat?, size: CGSize, density: CGFloat, anchor: CGPoint? = nil) {
        guard let value else { update(side, Camera()); return }
        guard value.isFinite, value > 0 else { return }
        let level = min(8, max(min(0.05, fit(size: size, density: density)), value))
        let map = projection(side, size: size, density: density)
        let ratio = level / (map.scale * max(1, density))
        let offset = CGPoint(x: (anchor?.x ?? size.width / 2) - size.width / 2,
                             y: (anchor?.y ?? size.height / 2) - size.height / 2)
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
        }), brush: brush, textDraft: Binding(get: { self[side].draft }, set: { self[side].draft = $0 }),
        finishText: { self.finishText(side, commit: $0) }, editText: {
            self.activate(side)
            self[side].selected = nil
            self[side].draft = $0
        })
    }

    /// No preview bitmap, selection adornments, metadata or source attachments
    /// are used here. Both complete images are rendered once, top aligned.
    func flattened() -> CGImage? {
        commitText()
        guard let old = history.document.original, let new = current.document.original else { return nil }
        let width = old.width + new.width, height = max(old.height, new.height)
        guard width > 0, height > 0, width <= 100_000, height <= 100_000, width * height <= 100_000_000 else {
            return nil
        }
        let profile = old.colorSpace?.name == CGColorSpace.displayP3 || new.colorSpace?.name == CGColorSpace.displayP3
            ? CGColorSpace.displayP3 : CGColorSpace.sRGB
        guard let space = CGColorSpace(name: profile),
              let cg = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                 bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        cg.clear(CGRect(x: 0, y: 0, width: width, height: height))
        cg.interpolationQuality = .none
        for side in Side.allCases {
            let doc = document(side)
            cg.saveGState()
            cg.translateBy(x: side == .history ? 0 : CGFloat(old.width), y: CGFloat(height) - doc.state.crop.height)
            cg.clip(to: doc.state.crop)
            doc.draw(in: cg, state: doc.state)
            cg.restoreGState()
        }
        return cg.makeImage()
    }
}
