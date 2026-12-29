import SwiftUI
import UniformTypeIdentifiers

private typealias BackgroundState<Value> = State<Value>

/// Each row has a dedicated place below the scrollable canvas. When a mark
/// needs an inspector, it borrows the film row without moving the canvas.
@MainActor
struct EditorBackgroundPanel: View {
    @Binding var background: ShotBackground
    let document: EditorDocument
    let compact: Bool
    let close: () -> Void
    var onInteraction: (Bool) -> Void = { _ in }
    var remember: Binding<Bool>?
    var inspector: AnyView?
    var returnToFilm: () -> Void = {}

    @Environment(\.locale) private var locale
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @StateObject private var wallpaper = EditorWallpaper()
    @BackgroundState private var importing = false
    @BackgroundState private var pending: URL?
    @BackgroundState private var failed = false
    @BackgroundState private var customImage: ShotBackground?
    @BackgroundState private var filePreview: CGImage?
    @BackgroundState private var desktopPreview: CGImage?
    @BackgroundState private var colorChange: Task<Void, Never>?
    @BackgroundState private var section = Section.gradient
    @BackgroundState private var aligning = false
    private var t: BackgroundText { BackgroundText(locale) }

    private enum Section: String, CaseIterable {
        case gradient = "渐变", solid = "纯色", picture = "图片"
    }

    private static let gradients = ShotBackground.gradientNames.indices.map {
        ShotBackground(style: .gradient($0)).thumbnail(side: 180)
    }
    private static let colors: [(String, UInt32)] = [
        ("黑色", 0x16181C), ("白色", 0xFFFFFF), ("红色", 0xEC4052), ("橙色", 0xFF8731),
        ("金色", 0xF5B627), ("绿色", 0x139461), ("蓝色", 0x188CE6), ("紫色", 0x8351EA),
        ("石墨灰", 0x50525A), ("云灰", 0xE8EBF1), ("樱粉", 0xFFBCBE), ("蜜桃", 0xFFD3AA),
        ("薄荷", 0xACEDCE), ("晴蓝", 0xB4DFFF), ("丁香", 0xD7CBFF)
    ]
    private static let alignments = ["左上", "顶部", "右上", "左侧", "居中", "右侧", "左下", "底部", "右下"]
    private static let swatches = colors.map { ShotBackground(style: .solid($0.1)).thumbnail(side: 1) }
    static func height(compact: Bool) -> CGFloat { compact ? 121 : 185 }

    var body: some View {
        let height = Self.height(compact: compact)
        VStack(spacing: 0) {
            title.frame(height: compact ? 34 : 46)
            Group {
                if let inspector {
                    inspector
                } else if section == .picture {
                    pictures
                } else {
                    filmstrip
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .disabled(pending != nil)
            KPDivider()
            adjustments
                .frame(height: compact ? 39 : 49)
                .disabled(background.style == .none || pending != nil)
        }
        .padding(.horizontal, compact ? 9 : 15)
        .frame(height: height)
        .font(.system(size: compact ? 11 : 12, weight: .medium))
        .lineLimit(1)
        .background(KPGlass(radius: compact ? 16 : 21))
        .background {
            if background.style == .wallpaper {
                EditorWallpaperEvents { screen in
                    guard !importing, pending == nil, !wallpaper.loading else { return }
                    refreshWallpaper(on: screen, automatic: true)
                }.allowsHitTesting(false)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image]) { result in
            switch result {
            case .success(let url): pending = url
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { failed = true }
            }
        }
        .task(id: pending) { if let pending { await load(pending) } }
        .alert(t("无法打开背景图片"), isPresented: $failed) {
            Button(t("好"), role: .cancel) {}
        } message: {
            Text(t("已保留当前背景。请确认图片可在本机读取，或换一张图片。"))
        }
        .onChange(of: source, initial: true) { _, source in
            switch source.style {
            case .image:
                section = .picture
                customImage = background
                filePreview = source.thumbnail(side: 64)
            case .wallpaper:
                section = .picture
                desktopPreview = source.hasImage ? source.thumbnail(side: 64) : nil
            case .gradient: section = .gradient
            case .solid: section = .solid
            case .none, .transparent: break
            }
        }
        .onDisappear {
            wallpaper.cancel()
            finishColorChange()
        }
    }

    private var title: some View {
        HStack(spacing: compact ? 6 : 10) {
            Text(t("背景")).font(.system(size: compact ? 12 : 14, weight: .semibold))
            HStack(spacing: 1) {
                ForEach(Section.allCases, id: \.self) { tab in
                    chip(t(tab.rawValue), selected: tab == section && inspector == nil, tab: true) {
                        if inspector != nil { returnToFilm() }
                        section = tab
                    }
                }
            }
            .padding(2).background(Color.primary.opacity(0.06), in: Capsule())
            chip(t("无背景"), selected: background.style == .none) { choose(.none) }
                .help(t("移除背景和留白"))
            chip(t("透明"), selected: background.style == .transparent, checker: true) {
                choose(ShotBackground(style: .transparent))
            }
            .help(t("透明背景，保留边距和阴影"))
            Spacer(minLength: 0)
            if let remember {
                Toggle(isOn: remember) {
                    Label(t("记住样式"), systemImage: remember.wrappedValue ? "pin.fill" : "pin")
                        .frame(height: 26).contentShape(Rectangle())
                }
                .toggleStyle(.button).buttonStyle(.borderless)
                .foregroundStyle(remember.wrappedValue ? KP.accent : KP.muted)
                .accessibilityIdentifier("editor.background.remember")
                .help(t("下次编辑新截图时沿用背景和布局。不保存图片或壁纸，不覆盖窗口截图样式。"))
            }
            Button {
                finishColorChange()
                background = source
            } label: {
                Label(t("还原参数"), systemImage: "arrow.counterclockwise")
                    .foregroundStyle(KP.accent)
                    .frame(height: 26).contentShape(Rectangle())
            }
            .disabled(background.style == .none || background == source || pending != nil)
            .help(t("保留当前背景，恢复默认边距、阴影、圆角、模糊和布局"))
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .background(Color.primary.opacity(0.07), in: Circle())
            }
            .accessibilityIdentifier("editor.background.close")
            .accessibilityLabel(t("收起背景面板")).help(t("收起背景面板"))
        }
        .buttonStyle(.plain)
    }

    private func chip(_ label: String, selected: Bool, tab: Bool = false, checker: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if checker {
                    Canvas { context, size in
                        let cell = size.width / 4
                        for i in 0..<16 where (i / 4 + i % 4).isMultiple(of: 2) {
                            let r = CGRect(x: CGFloat(i % 4) * cell, y: CGFloat(i / 4) * cell, width: cell, height: cell)
                            context.fill(Path(r), with: .color(.gray.opacity(0.68)))
                        }
                    }
                    .frame(width: 12, height: 12).background(.white).clipShape(RoundedRectangle(cornerRadius: 3))
                }
                Text(label)
            }
            .padding(.horizontal, compact ? 8 : 12).frame(height: compact ? 23 : 26)
            .foregroundStyle(selected ? (tab ? .white : KP.accent) : Color.primary)
            .background(selected ? (tab ? KP.selection : KP.highlight) : Color.primary.opacity(tab ? 0 : 0.055),
                        in: Capsule())
            .overlay {
                if selected && (differentiate || contrast == .increased) {
                    Capsule().strokeBorder(Color.primary, lineWidth: 1.5)
                }
            }
            .contentShape(Capsule())
        }
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var filmstrip: some View {
        let samples: [BackgroundFilmstrip.Sample] = section == .gradient
            ? ShotBackground.gradientNames.indices.map { i in
                .init(name: t(ShotBackground.gradientNames[i]), style: .gradient(i), artwork: Self.gradients[i])
            }
            : Self.colors.indices.map { i in
                .init(name: t(Self.colors[i].0), style: .solid(Self.colors[i].1), artwork: Self.swatches[i])
            }
        return HStack(spacing: 6) {
            BackgroundFilmstrip(samples: samples, document: document, compact: compact,
                                selected: background.style) { choose(ShotBackground(style: $0)) }
                .id(section)
            if section == .solid {
                VStack(spacing: 4) {
                    ColorPicker(t("自定颜色"), selection: color, supportsOpacity: false)
                        .labelsHidden().controlSize(.regular).help(t("自定背景颜色"))
                    if !compact { Text(t("自定")).font(.system(size: 11)) }
                }
                .frame(width: 52)
            }
        }
    }

    private var pictures: some View {
        HStack(spacing: compact ? 7 : 12) {
            sourceButton(.wallpaper, title: t("桌面壁纸"), icon: "desktopcomputer", preview: desktopPreview) {
                refreshWallpaper(on: NSApp.keyWindow?.screen ?? NSScreen.main)
            }.help(t("读取当前屏幕的桌面壁纸，再次点击刷新"))
            sourceButton(.image, title: t(customImage == nil ? "选取图片…" : "自选图"),
                         icon: "photo", preview: filePreview) {
                wallpaper.cancel()
                if let customImage {
                    if background.style != .image { choose(customImage) }
                } else { importing = true }
            }
            if customImage != nil {
                Button { wallpaper.cancel(); importing = true } label: {
                    Image(systemName: "plus").frame(width: 28, height: 30)
                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain).help(t("更换图片…")).accessibilityLabel(t("更换图片…"))
            }
            if pending != nil || wallpaper.loading {
                ProgressView().controlSize(.small)
            }
            if wallpaper.unavailable {
                Text(t("壁纸不可用，点按重试")).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            if background.hasImage {
                adjustment(t("模糊"), \.blur, limit: 60).frame(maxWidth: 270)
            }
        }
    }

    private func sourceButton(_ style: ShotBackground.Style, title: String, icon: String, preview: CGImage?,
                              action: @escaping () -> Void) -> some View {
        let chosen = background.style == style
        return Button(action: action) {
            HStack(spacing: 6) {
                if let preview {
                    Image(decorative: preview, scale: 2).resizable()
                        .frame(width: compact ? 22 : 38, height: compact ? 22 : 38)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                } else {
                    Image(systemName: icon)
                }
                Text(title)
                if chosen { Image(systemName: "checkmark") }
            }
            .padding(.horizontal, compact ? 8 : 15).frame(height: compact ? 32 : 56)
            .foregroundStyle(chosen ? KP.accent : Color.primary)
            .background(chosen ? KP.highlight : Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private var adjustments: some View {
        HStack(spacing: compact ? 8 : 14) {
            Picker(t("画布比例"), selection: $background.ratio) {
                Text(t("自动")).tag(nil as CGFloat?)
                ForEach(ShotBackground.ratios.indices, id: \.self) { i in
                    Text(ShotBackground.ratios[i].0).tag(Optional(ShotBackground.ratios[i].1))
                }
            }
            .labelsHidden().frame(width: compact ? 78 : 92)
            .accessibilityLabel(t("画布比例")).help(t("画布比例"))
            Button { aligning.toggle() } label: {
                Label(t("对齐"), systemImage: "square.grid.3x3")
                    .padding(.horizontal, compact ? 6 : 10).frame(height: 26)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(background.ratio == nil)
            .accessibilityValue(t(Self.alignments[selectedAlignment]))
            .help(t("选择固定画布比例后，可调整截图在画布中的位置"))
            .popover(isPresented: $aligning, arrowEdge: .top) { alignmentGrid }
            Divider().frame(height: 20)
            adjustment(t("边距"), \.padding, limit: 180)
            adjustment(t("阴影"), \.shadow, limit: 60)
            adjustment(t("圆角"), \.cornerRadius, limit: 50)
        }
    }

    private var selectedAlignment: Int {
        guard background.ratio != nil, Self.alignments.indices.contains(background.alignment) else { return 4 }
        return background.alignment
    }

    private var alignmentGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(31), spacing: 3), count: 3), spacing: 3) {
            ForEach(0..<9, id: \.self) { index in
                let chosen = selectedAlignment == index
                Button {
                    background.alignment = index
                    aligning = false
                } label: {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(chosen ? KP.accent : Color.secondary.opacity(0.6))
                        .frame(width: 10, height: 10)
                        .offset(x: CGFloat(index % 3 - 1) * 5, y: CGFloat(index / 3 - 1) * 5)
                        .frame(width: 27, height: 27)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(chosen ? KP.accent : KP.line,
                                                                             lineWidth: chosen ? 2 : 1))
                        .frame(width: 31, height: 31).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel(t(Self.alignments[index])).help(t(Self.alignments[index]))
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .disabled(background.ratio == nil)
        .frame(width: 99).padding(12)
    }

    private func adjustment(_ title: String, _ key: WritableKeyPath<ShotBackground, CGFloat>,
                            limit: CGFloat) -> some View {
        let value = Binding(get: { background[keyPath: key] }, set: { background[keyPath: key] = $0.rounded() })
        let slider = Slider(value: value, in: 0...limit, onEditingChanged: { active in
            if active { finishColorChange() }
            onInteraction(active)
        })
        .controlSize(.small).accessibilityLabel(title)
        let label = Text(title).foregroundStyle(KP.muted)
        let readout = Text("\(Int(value.wrappedValue)) pt").monospacedDigit()
            .frame(width: 44, alignment: .trailing)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 7) {
                label
                slider.frame(minWidth: 85)
                readout
            }
            VStack(spacing: 0) {
                HStack(spacing: 3) { label; Spacer(minLength: 0); readout }
                slider
            }
        }
    }

    // The preview tracks image changes only, without re-decoding a thumbnail
    // on every adjustment to the frame or blur radius.
    private var source: ShotBackground {
        var value = ShotBackground()
        value.useSource(from: background)
        value.blur = 0
        return value
    }

    private func refreshWallpaper(on screen: NSScreen?, automatic: Bool = false) {
        finishColorChange()
        if background.style == .image { customImage = background }
        wallpaper.refresh($background, automatic: automatic) {
            guard let screen else { return nil }
            return await DesktopWallpaper.current(on: screen)
        }
    }

    private func choose(_ source: ShotBackground) {
        wallpaper.cancel()
        finishColorChange()
        if background.style == .image { customImage = background }
        background.useSource(from: source)
    }

    private func load(_ url: URL) async {
        let original = background
        let source = await Task.detached(priority: .userInitiated) { ShotBackground.load(url) }.value
        guard !Task.isCancelled, pending == url else { return }
        pending = nil
        guard original == background else { return }
        guard let source else { failed = true; return }
        choose(source)
    }

    static func color(_ rgb: UInt32) -> Color {
        Color(.sRGB, red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
              blue: Double(rgb & 255) / 255)
    }

    static func rgb(_ color: Color) -> UInt32? {
        guard let value = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        func byte(_ channel: CGFloat) -> UInt32 { UInt32((min(1, max(0, channel)) * 255).rounded()) }
        return byte(value.redComponent) << 16 | byte(value.greenComponent) << 8 | byte(value.blueComponent)
    }

    // The macOS color panel streams changes without a slider editing callback.
    // Group each continuous drag so undo restores the preceding background.
    private var color: Binding<Color> {
        Binding(get: {
            if case .solid(let rgb) = background.style { return Self.color(rgb) }
            return KP.accent
        }, set: { color in
            guard let rgb = Self.rgb(color), background.style != .solid(rgb) else { return }
            wallpaper.cancel()
            if colorChange == nil { onInteraction(true) }
            colorChange?.cancel()
            background.useSource(from: ShotBackground(style: .solid(rgb)))
            colorChange = Task {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                finishColorChange()
            }
        })
    }

    private func finishColorChange() {
        guard let colorChange else { return }
        colorChange.cancel()
        self.colorChange = nil
        onInteraction(false)
    }
}
