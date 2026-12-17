import SwiftUI

private typealias CompareState<Value> = State<Value>

@MainActor
struct ComparisonView: View {
    @ObservedObject var session: ComparisonSession
    var thumbnailProvider: ((UUID) async -> CGImage?)?
    @Environment(\.displayScale) private var density
    @CompareState private var sideBySide = false
    @CompareState private var zoom: CGFloat?
    @CompareState private var firstVisible: UUID?

    private var region: ComparisonRegion? {
        guard let old = session.old, let registration = session.alignment else { return nil }
        return ComparisonRegion(current: dimensions(session.current), old: dimensions(old), alignment: registration)
    }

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
                tools(stageSize)
                    .frame(height: headerHeight)
                stage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(KP.canvas)
                history(compact: compact, width: frame.size.width)
                    .frame(height: railHeight)
            }
            .background(KP.background)
        }
        .onChange(of: session.selectedID) { _, _ in sideBySide = false; zoom = nil }
        .onChange(of: sideBySide) { _, _ in zoom = nil }
        .tint(KP.accent)
    }

    private func tools(_ size: CGSize) -> some View {
        let paired = session.old != nil
        let viewport = CGSize(width: paired && split == nil ? (size.width - 1) / 2 : size.width,
                              height: size.height - (paired ? 30 : 0))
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
                } else if paired {
                    Label(region == nil ? "未能可靠对齐，已并排显示" : "并排查看", systemImage: "rectangle.split.2x1")
                } else {
                    Label("当前截图", systemImage: "photo")
                    Text(verbatim: "\(session.current.width) × \(session.current.height) px").foregroundStyle(KP.muted)
                }
                Spacer(minLength: 10)
                zoomControls(fit: fit)
            }
            .font(.system(size: 13, weight: .medium)).monospacedDigit()
            if region != nil && !session.selecting && session.selectionError == nil {
                Picker("对照方式", selection: $sideBySide) {
                    Text("滑杆").tag(false)
                    Text("并排").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented)
                .frame(width: 160).accessibilityLabel("对照方式")
            }
        }
        .padding(.horizontal, 18)
        .lineLimit(1)
    }

    private func zoomControls(fit: CGFloat) -> some View {
        let levels: [CGFloat] = [0.05, 0.1, 0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4, 6, 8]
        let level = zoom ?? fit
        return HStack(spacing: 2) {
            Button { zoom = levels.last { $0 < level - 0.001 } } label: {
                Image(systemName: "minus").frame(width: 28, height: 28).contentShape(Circle())
            }.disabled(level <= 0.05).accessibilityLabel("缩小").help("缩小").keyboardShortcut("-")
            Menu {
                Button("适合窗口") { zoom = nil }.keyboardShortcut("0")
                Button("实际像素") { zoom = 1 }.keyboardShortcut("1")
                Divider()
                ForEach(levels, id: \.self) { amount in
                    Button("\(Int(amount * 100))%") { zoom = amount }
                }
            } label: {
                Text(zoom == nil ? "适合窗口" : "\(Int((level * 100).rounded()))%").monospacedDigit()
            }
            .menuStyle(.borderlessButton).frame(width: 86)
            .accessibilityLabel("缩放比例").help("双指捏合缩放，双击切换实际像素与适合窗口")
            Button { zoom = levels.first { $0 > level + 0.001 } } label: {
                Image(systemName: "plus").frame(width: 28, height: 28).contentShape(Circle())
            }.disabled(level >= 8).accessibilityLabel("放大").help("放大").keyboardShortcut("=")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 3).padding(.vertical, 2)
        .background(KPGlass(radius: 16))
    }

    private var stage: some View {
        VStack(spacing: 0) {
            if let old = session.old {
                HStack(spacing: 5) {
                    if let chosen = session.candidates.first(where: { $0.id == session.selectedID }) {
                        caption("历史", date: chosen.date, image: old)
                    }
                    Spacer(minLength: 0)
                    if let split, split.focus != split.overlap, zoom == nil {
                        Text("斜纹处无对应区域").font(.system(size: 11))
                            .foregroundStyle(KP.muted).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    caption("当前", date: session.date, image: session.current)
                }
                .padding(.horizontal, 18).padding(.top, 8).frame(height: 30)
                if let split {
                    ComparisonCanvas(image: session.current, previous: old, region: split, density: density, zoom: $zoom)
                        .help("拖动分隔线对照，双击分隔线可居中。斜纹表示无对应区域。")
                } else {
                    HStack(spacing: 0) {
                        ComparisonCanvas(image: old, density: density, zoom: $zoom)
                        Divider()
                        ComparisonCanvas(image: session.current, density: density, zoom: $zoom)
                    }
                }
            } else {
                ComparisonCanvas(image: session.current, density: density, zoom: $zoom)
            }
        }
    }

    private func caption(_ title: String, date: Date, image: CGImage) -> some View {
        HStack(spacing: 8) {
            Text(title).fontWeight(.semibold)
            Text(Self.timestamp.string(from: date)).foregroundStyle(KP.muted)
            Text(verbatim: "\(image.width) × \(image.height) px").foregroundStyle(KP.muted)
        }.monospacedDigit().font(.system(size: 12)).lineLimit(1)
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
                if session.searching { ProgressView().controlSize(.small) }
                if let message = session.status {
                    Text(message).foregroundStyle(KP.muted).help(message)
                } else if !cards.isEmpty && session.selectedID == nil {
                    Text("选择一张历史截图开始对照").foregroundStyle(KP.muted)
                }
                Spacer(minLength: 6)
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
        .accessibilityLabel("历史截图 \(timestamp)")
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
