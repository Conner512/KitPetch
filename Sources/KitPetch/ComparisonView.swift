import SwiftUI

private typealias CompareState<Value> = State<Value>

@MainActor
struct ComparisonView: View {
    @ObservedObject var session: ComparisonSession
    var thumbnailProvider: ((UUID) async -> CGImage?)?
    var openClipboard: (() -> Void)?
    @CompareState private var targeted = false
    @Environment(\.displayScale) private var density
    @CompareState private var sideBySide = false
    @CompareState private var zoom: CGFloat?
    @CompareState private var firstVisible: UUID?

    private var region: ComparisonRegion? {
        guard let old = session.old, let registration = session.alignment else { return nil }
        return ComparisonRegion(current: dimensions(session.current), old: dimensions(old), alignment: registration)
    }

    private var outputBusy: Bool { session.outputTask != nil || session.loadingDrop }

    private var split: ComparisonRegion? { sideBySide ? nil : region }

    private func dimensions(_ image: CGImage) -> CGSize {
        CGSize(width: image.width, height: image.height)
    }

    private static let timestamp: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "zh_Hans_CN")
        format.dateFormat = "M月d日 HH:mm:ss"
        return format
    }()

    var body: some View {
        GeometryReader { frame in
            let compact = frame.size.height < 560
            let railHeight: CGFloat = session.candidates.isEmpty ? 66 : compact ? 128 : 158
            let headerHeight: CGFloat = compact ? 46 : 54
            let stageSize = CGSize(width: frame.size.width, height: frame.size.height - headerHeight - railHeight)
            VStack(spacing: 0) {
                Group {
                    if split == nil, let pair = session.workspace {
                        ComparisonTools(pair: pair, canSlide: region != nil, sideBySide: $sideBySide,
                                        compact: frame.size.width < 900, busy: outputBusy,
                                        copy: { session.renderPair(pair) }) {
                            session.exportPair(pair)
                        }
                    } else {
                        tools(stageSize)
                    }
                }
                .frame(height: headerHeight)
                stage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(KP.canvas)
                history(compact: compact, width: frame.size.width)
                    .frame(height: railHeight)
            }
            .background(KP.background)
        }
        .onDrop(of: ComparisonImageDrop.accepted, isTargeted: $targeted) { providers in
            session.acceptDrop(providers)
        }
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(KP.accent.opacity(0.07))
                    .strokeBorder(KP.accent, lineWidth: 2)
                    .overlay {
                        Label(session.old != nil ? "松开以替换参考图" : "松开以并排对照", systemImage: "photo.badge.plus")
                            .font(.system(size: 14, weight: .medium))
                            .padding(.horizontal, 18).frame(height: 42)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .padding(6).allowsHitTesting(false)
            }
        }
        .onChange(of: session.manualActive) { _, _ in sideBySide = false; zoom = nil }
        .onChange(of: session.selectedID) { _, _ in sideBySide = false; zoom = nil }
        .onChange(of: sideBySide) { _, _ in session.workspace?.commitText(); zoom = nil }
        .tint(KP.accent)
    }

    private func tools(_ size: CGSize) -> some View {
        let viewport = CGSize(width: size.width, height: size.height - (split == nil ? 0 : 30))
        let pixels = split?.focus.size ?? dimensions(session.current)
        let fit = ComparisonProjection.fit(pixels, viewport, density)
        return ZStack {
            HStack(spacing: 8) {
                if session.selecting {
                    ProgressView().controlSize(.small)
                    Text("正在对齐…")
                } else if let message = session.selectionError {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(message).help(message)
                } else if let split {
                    Label("重叠区域", systemImage: "rectangle.on.rectangle")
                    Text(verbatim: "\(Int(split.overlap.width)) × \(Int(split.overlap.height)) px")
                        .foregroundStyle(KP.muted)
                    if let pair = session.workspace {
                        ComparisonDifferenceButton(pair: pair, compact: size.width < 900)
                    }
                } else {
                    Label("当前截图", systemImage: "photo")
                    Text(verbatim: "\(session.current.width) × \(session.current.height) px").foregroundStyle(KP.muted)
                }
                Spacer(minLength: 10)
                if split != nil, let pair = session.workspace {
                    ComparisonCopyButton(compact: size.width < 900) { session.renderPair(pair) }.disabled(outputBusy)
                    Button("标注与导出") { sideBySide = true }.help("进入并排视图标注和导出")
                }
                ComparisonZoomControls(zoom: $zoom, fit: fit)
            }
            .font(.system(size: 13, weight: .medium)).monospacedDigit()
            if region != nil && !session.selecting && session.selectionError == nil {
                Picker("对照方式", selection: $sideBySide) {
                    Text("滑杆").tag(false)
                    Text("并排").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented)
                .frame(width: size.width < 900 ? 112 : 160).accessibilityLabel("对照方式")
            }
        }
        .padding(.horizontal, 18)
        .lineLimit(1)
    }

    private var stage: some View {
        VStack(spacing: 0) {
            if split == nil, let pair = session.workspace {
                let chosen = session.candidates.first { $0.id == session.selectedID }
                ComparisonPairStage(pair: pair, historyDate: chosen.map { Self.timestamp.string(from: $0.date) } ?? "",
                                    currentDate: Self.timestamp.string(from: session.date), density: density)
            } else if let old = session.old, let split, let pair = session.workspace {
                HStack(spacing: 5) {
                    caption(pair, side: pair.order.left, reference: old)
                    Spacer(minLength: 0)
                    if split.focus != split.overlap, zoom == nil {
                        Text("斜纹处无对应区域").font(.system(size: 11))
                            .foregroundStyle(KP.muted).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    caption(pair, side: pair.order.right, reference: old)
                }
                .padding(.horizontal, 18).padding(.top, 8).frame(height: 30)
                ComparisonCanvas(image: session.current, previous: old, region: split, density: density, zoom: $zoom,
                                 pair: pair)
                    .help("拖动分隔线对照，双击分隔线可居中。斜纹表示无对应区域。")
            } else {
                ComparisonCanvas(image: session.current, density: density, zoom: $zoom)
            }
        }
    }

    private func caption(_ pair: ComparisonWorkspace, side: ComparisonWorkspace.Side, reference: CGImage) -> some View {
        let date = side == .current ? session.date : session.candidates.first { $0.id == session.selectedID }?.date
        let image = side == .current ? session.current : reference
        return HStack(spacing: 8) {
            Text(pair.title(side)).fontWeight(.semibold)
            if let date { Text(Self.timestamp.string(from: date)).foregroundStyle(KP.muted) }
            Text(verbatim: "\(image.width) × \(image.height) px").foregroundStyle(KP.muted)
        }.monospacedDigit().font(.system(size: 12)).lineLimit(1)
    }

    @ViewBuilder private var manualControls: some View {
        if session.hasManualReference {
            HStack(spacing: 0) {
                Button(action: session.showManualReference) {
                    Label("手动参考", systemImage: "photo")
                        .padding(.leading, 10).padding(.trailing, 4).frame(height: 26)
                        .contentShape(Rectangle())
                }
                .help("查看手动拖入的图片")
                .accessibilityAddTraits(session.manualActive ? [.isSelected] : [])
                Button(action: session.removeManualReference) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .medium))
                        .frame(width: 24, height: 26).contentShape(Rectangle())
                }.accessibilityLabel("移除手动参考图").help("移除手动参考图及其对照标注")
            }
            .foregroundStyle(session.manualActive ? KP.accent : KP.muted)
            .background(session.manualActive ? KP.highlight : KP.canvas.opacity(0.55), in: Capsule())
        }
        Button { openClipboard?() } label: {
            Label(session.hasManualReference ? "剪贴板" : "从剪贴板拖入图片", systemImage: "clipboard")
                .foregroundStyle(KP.accent).frame(height: 26).contentShape(Rectangle())
        }.help("打开剪贴板，将一张图片拖到对照窗口。也可从访达拖入本机图片。")
    }

    private func history(compact: Bool, width: CGFloat) -> some View {
        let cards = session.candidates
        let shown = max(1, Int((width - 22) / (compact ? 142 : 164)))
        let itemWidth = max(1, (width - 22) / CGFloat(shown) - 10)
        let first = cards.firstIndex { $0.id == firstVisible } ?? 0
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("相似截图").font(.system(size: 14, weight: .semibold))
                if !cards.isEmpty {
                    Text(verbatim: String(cards.count)).monospacedDigit()
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }
                if session.loadingDrop || session.searching { ProgressView().controlSize(.small) }
                if session.loadingDrop {
                    Text("正在读取图片…").foregroundStyle(KP.muted)
                } else if let error = session.dropError {
                    Text(error).foregroundStyle(.orange).help(error).truncationMode(.tail)
                } else if let message = session.status {
                    Text(message).foregroundStyle(KP.muted).help(message)
                } else if !cards.isEmpty && session.selectedID == nil && !session.manualActive {
                    Text("选择一张截图开始对照").foregroundStyle(KP.muted)
                }
                Spacer(minLength: 6)
                manualControls.fixedSize()
                Divider().frame(height: 16)
                Button {
                    if session.searching { session.cancelSearch() }
                    else { session.searchAgain() }
                } label: {
                    Label(session.searching ? "停止查找" : "重新查找",
                          systemImage: session.searching ? "stop.circle" : "arrow.clockwise")
                }.foregroundStyle(KP.accent)
                if cards.count > shown {
                    Divider().frame(height: 16)
                    Button { firstVisible = cards[max(0, first - shown)].id } label: {
                        Image(systemName: "chevron.left").frame(width: 25, height: 25).contentShape(Circle())
                    }.disabled(first == 0).accessibilityLabel("上一组截图")
                    Button { firstVisible = cards[min(cards.count - 1, first + shown)].id } label: {
                        Image(systemName: "chevron.right").frame(width: 25, height: 25).contentShape(Circle())
                    }.disabled(first + shown >= cards.count).accessibilityLabel("下一组截图")
                }
            }
            .lineLimit(1).buttonStyle(.plain)
            .font(.system(size: 12.5, weight: .medium))
            .padding(.horizontal, 18).frame(height: cards.isEmpty ? 66 : compact ? 36 : 41)
            if !cards.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 10) {
                        ForEach(cards) { candidate in
                            ComparisonCard(candidate: candidate, selected: session.selectedID == candidate.id,
                                           timestamp: Self.timestamp.string(from: candidate.date),
                                           thumbnail: { id in
                                if let thumbnailProvider { return await thumbnailProvider(id) }
                                return await session.thumbnail(id)
                            }, select: { session.select(candidate.id) })
                            .frame(width: itemWidth)
                        }
                    }.scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned)
                .scrollPosition(id: $firstVisible, anchor: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 9)
            }
        }
    }
}

private struct ComparisonCard: View {
    let candidate: ComparisonCandidate
    let selected: Bool
    let timestamp: String
    let thumbnail: (UUID) async -> CGImage?
    let select: () -> Void
    @CompareState private var preview: CGImage?
    @CompareState private var loading = true
    @CompareState private var hovered = false

    var body: some View {
        Button(action: select) {
            VStack(spacing: 5) {
                let edge = RoundedRectangle(cornerRadius: 10, style: .continuous)
                ZStack {
                    edge.fill(KP.canvas.opacity(0.68))
                    if let preview {
                        Image(decorative: preview, scale: 1)
                            .resizable().interpolation(.high).scaledToFit()
                    } else if loading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "photo").foregroundStyle(KP.muted)
                    }
                }
                .clipShape(edge)
                .overlay(edge.strokeBorder(selected ? KP.selection : hovered ? KP.muted : KP.line,
                                           lineWidth: selected ? 2 : 1))
                .overlay(alignment: .topTrailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
                            .foregroundStyle(.white, KP.selection).font(.system(size: 17, weight: .medium))
                            .padding(6)
                    }
                }
                Text(timestamp).font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                    .lineLimit(1).monospacedDigit()
                    .foregroundStyle(selected ? KP.accent : KP.muted)
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel("相似截图 \(timestamp)")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .help("\(timestamp)  ·  \(candidate.width) × \(candidate.height) px")
        .task(id: candidate.id) {
            loading = true
            let image = await thumbnail(candidate.id)
            guard !Task.isCancelled else { return }
            preview = image
            loading = false
        }
        .onDisappear { preview = nil }
    }
}
