import SwiftUI

/// The selection is stored in source pixels. Resizing the editor only changes
/// the mapping between the view and those pixels, never the exported region.
struct RecordingSizing {
    enum Side { case width, height }
    private(set) var edit: RecordingFrameEdit
    let format: RecordingFormat
    private(set) var width: String
    private(set) var height: String
    private(set) var error: String?

    init(_ edit: RecordingFrameEdit, format: RecordingFormat) {
        self.edit = edit
        self.format = format
        width = String(Int(edit.outputSize.width))
        height = String(Int(edit.outputSize.height))
    }

    var percent: Int { Int((edit.outputSize.width / edit.crop.width * 100).rounded()) }
    var quantum: CGFloat { format == .gif ? 1 : 2 }

    mutating func reset() {
        self = Self(RecordingFrameEdit(sourceSize: edit.sourceSize), format: format)
    }

    private func output(for region: CGRect, scale: CGFloat) -> CGSize? {
        func aligned(_ length: CGFloat) -> CGFloat { (scale * length / quantum).rounded() * quantum }
        let result = CGSize(width: aligned(region.width), height: aligned(region.height))
        let long = max(result.width, result.height), short = min(result.width, result.height)
        guard short >= 16, long <= (format == .gif ? CGFloat(RecordingSize.gifLongEdge) : 4096), short <= 2304 else { return nil }
        return result
    }

    func resized(to percent: Int) -> RecordingFrameEdit? {
        guard let size = output(for: edit.crop, scale: CGFloat(percent) / 100) else { return nil }
        return RecordingFrameEdit(sourceSize: edit.sourceSize, crop: edit.crop, outputSize: size)
    }

    mutating func set(_ side: Side, text: String) {
        if side == .width { width = text } else { height = text }
        guard let value = Int(text), value > 0, value <= 4096 else {
            error = "请输入有效的像素值"
            return
        }
        guard format == .gif || value.isMultiple(of: 2) else {
            error = "视频宽高须为偶数"
            return
        }
        let scale = CGFloat(value) / (side == .width ? edit.crop.width : edit.crop.height)
        guard let size = output(for: edit.crop, scale: scale) else {
            error = format == .gif ? "每边 16–\(RecordingSize.gifLongEdge) px" : "短边 16–2304，长边 ≤ 4096"
            return
        }
        self = Self(RecordingFrameEdit(sourceSize: edit.sourceSize, crop: edit.crop, outputSize: size), format: format)
    }

    /// Convert the AppKit resize handles to top-left source coordinates.
    /// The original selection and scale remain fixed throughout a gesture.
    func dragged(_ action: RegionGeometry.Drag, from start: CGPoint, to end: CGPoint,
                 in size: CGSize) -> RecordingFrameEdit {
        let source = edit.sourceSize
        guard size.width > 0, size.height > 0 else { return edit }
        let bounds = CGRect(origin: .zero, size: source)
        let geo = RegionGeometry(bounds: bounds, scale: 1 / quantum, minimumSide: 16)
        func point(_ p: CGPoint) -> CGPoint {
            CGPoint(x: min(source.width, max(0, p.x / size.width * source.width)),
                    y: min(source.height, max(0, (1 - p.y / size.height) * source.height)))
        }
        let rect = geo.drag(action, from: point(start), to: point(end),
                            original: CaptureGeometry.flipped(edit.crop, height: source.height))
        guard geo.valid(rect) else { return edit }
        let crop = CaptureGeometry.flipped(rect, height: source.height)
        let scale = edit.outputSize.width / edit.crop.width
        let output = crop.size == edit.crop.size ? edit.outputSize : self.output(for: crop, scale: scale) ?? crop.size
        return RecordingFrameEdit(sourceSize: source, crop: crop, outputSize: output)
    }

    func displayed(in size: CGSize) -> CGRect {
        edit.crop.applying(.init(scaleX: size.width / edit.sourceSize.width, y: size.height / edit.sourceSize.height))
    }
}

struct RecordingCropOverlay: View {
    @Binding var sizing: RecordingSizing
    let pause: () -> Void
    @ViewState private var gesture: (original: RecordingSizing, action: RegionGeometry.Drag)?

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let rect = sizing.displayed(in: size)
            let frame = CGRect(origin: .zero, size: size)
            Canvas { context, _ in
                context.translateBy(x: 7, y: 7)
                var outside = Path(frame)
                outside.addRect(rect)
                context.fill(outside, with: .color(.black.opacity(0.54)), style: FillStyle(eoFill: true))
                if gesture != nil {
                    var grid = Path()
                    for t in [CGFloat(1)/3, CGFloat(2)/3] {
                        let x = rect.minX + t * rect.width, y = rect.minY + t * rect.height
                        grid.move(to: CGPoint(x: x, y: rect.minY))
                        grid.addLine(to: CGPoint(x: x, y: rect.maxY))
                        grid.move(to: CGPoint(x: rect.minX, y: y))
                        grid.addLine(to: CGPoint(x: rect.maxX, y: y))
                    }
                    context.stroke(grid, with: .color(.white.opacity(0.55)), lineWidth: 0.7)
                }
                context.stroke(Path(rect), with: .color(.black.opacity(0.4)), lineWidth: 2)
                context.stroke(Path(rect), with: .color(.white), lineWidth: 1)
                for handle in RegionGeometry.Handle.allCases {
                    let pt = handle.point(in: rect)
                    let knob = Path(roundedRect: CGRect(x: pt.x - 5, y: pt.y - 5, width: 10, height: 10),
                                    cornerRadius: 3)
                    context.fill(knob, with: .color(.white))
                    context.stroke(knob, with: .color(.black.opacity(0.5)), lineWidth: 1)
                }
            }
            .padding(-7)
            .allowsHitTesting(false)
            Color.clear.contentShape(Rectangle().inset(by: -7))
                .gesture(DragGesture(minimumDistance: 1).onChanged { event in
                    if gesture == nil {
                        pause()
                        let point = CGPoint(x: event.startLocation.x, y: size.height - event.startLocation.y)
                        var action = RegionGeometry(bounds: frame, scale: 1)
                            .action(at: point, in: CaptureGeometry.flipped(rect, height: size.height))
                        if action == .move && sizing.edit.crop.size == sizing.edit.sourceSize { action = .select }
                        gesture = (sizing, action)
                    }
                    guard let gesture else { return }
                    let edit = gesture.original.dragged(gesture.action, from: event.startLocation,
                                                        to: event.location, in: size)
                    sizing = RecordingSizing(edit, format: sizing.format)
                }.onEnded { _ in gesture = nil })
                .help("拖动画面选取区域，拖动边缘调整大小，拖动选区内部移动")
                .accessibilityLabel("裁剪录制画面")
        }
    }
}

struct RecordingSizeBar: View {
    @Binding var sizing: RecordingSizing
    let narrow: Bool
    let preview: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: narrow ? 9 : 14) {
                Text("输出尺寸").fontWeight(.semibold)
                HStack(spacing: 8) {
                    dimension(.width, label: "宽")
                    Image(systemName: "link")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KP.accent)
                        .help("宽高同步调整，保持裁剪区域的比例")
                    dimension(.height, label: "高")
                    Text("px").fixedSize().foregroundStyle(KP.muted)
                }
                Divider().frame(height: 19)
                scaleMenu
                Divider().frame(height: 19)
                Button("还原画面") { sizing.reset() }
                    .buttonStyle(.plain)
                    .frame(minWidth: narrow ? 68 : 90)
                    .disabled(sizing.edit.isIdentity && sizing.error == nil)
                    .help("恢复完整画面和原始尺寸，保留已选时间范围")
                Button(action: preview) {
                    Text("预览裁剪").fontWeight(.medium)
                        .frame(width: narrow ? 92 : 114, height: 30)
                        .background(Color.primary.opacity(0.085), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(sizing.error != nil)
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.leading, narrow ? 14 : 20)
            .padding(.trailing, 7)
            .frame(height: 44)
            .background(KPGlass(radius: 22))
            if let error = sizing.error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.red)
            }
        }
    }

    private var scaleMenu: some View {
        Menu {
            ForEach([25, 50, 75, 100, 125, 150, 200], id: \.self) { percent in
                let scaled = sizing.resized(to: percent)
                Button {
                    if let scaled { sizing = RecordingSizing(scaled, format: sizing.format) }
                } label: {
                    if sizing.percent == percent {
                        Label("\(percent)%", systemImage: "checkmark")
                    } else {
                        Text("\(percent)%")
                    }
                }.disabled(scaled == nil)
            }
        } label: {
            Text(verbatim: "\(sizing.percent)%").monospacedDigit()
        }
        .menuStyle(.borderlessButton)
        .frame(width: narrow ? 67 : 77)
        .help("按裁剪后的画面尺寸缩放")
    }

    private func dimension(_ side: RecordingSizing.Side, label: String) -> some View {
        TextField(label, text: Binding(get: { side == .width ? sizing.width : sizing.height },
                                       set: { sizing.set(side, text: $0) }))
            .textFieldStyle(.plain)
            .font(.system(size: 14, weight: .medium))
            .monospacedDigit().multilineTextAlignment(.center)
            .padding(.horizontal, 5)
            .frame(width: narrow ? 63 : 78, height: 28)
            .background(KP.canvas, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(KP.line, lineWidth: 0.7)
                .allowsHitTesting(false))
            .accessibilityLabel("输出" + label + "度，像素")
            .help("输出" + label + "度（像素），等比缩放")
            .onSubmit {}
    }
}
