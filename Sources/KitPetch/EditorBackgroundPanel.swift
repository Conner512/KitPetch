import SwiftUI
import UniformTypeIdentifiers

private typealias BackgroundState<Value> = State<Value>

/// The editor owns undo and the current background. The panel only keeps the
/// last imported image handy while comparing it with other backgrounds.
@MainActor
struct EditorBackgroundPanel: View {
    @Binding var background: ShotBackground
    let close: () -> Void
    var onInteraction: (Bool) -> Void = { _ in }

    @StateObject private var wallpaper = EditorWallpaper()
    @BackgroundState private var importing = false
    @BackgroundState private var pending: URL?
    @BackgroundState private var failed = false
    @BackgroundState private var customImage: ShotBackground?
    @BackgroundState private var filePreview: CGImage?
    @BackgroundState private var desktopPreview: CGImage?
    @BackgroundState private var colorChange: Task<Void, Never>?

    private static let gradients = ShotBackground.gradientNames.indices.map {
        ShotBackground(style: .gradient($0)).thumbnail(side: 80)
    }
    private static let colors: [(String, UInt32)] = [
        ("黑色", 0x16181C), ("白色", 0xFFFFFF), ("红色", 0xEC4052), ("橙色", 0xFF8731),
        ("金色", 0xF5B627), ("绿色", 0x139461), ("蓝色", 0x188CE6), ("紫色", 0x8351EA),
        ("石墨灰", 0x50525A), ("云灰", 0xE8EBF1), ("樱粉", 0xFFBCBE), ("蜜桃", 0xFFD3AA),
        ("薄荷", 0xACEDCE), ("晴蓝", 0xB4DFFF), ("丁香", 0xD7CBFF)
    ]
    private static let alignments = ["左上", "顶部", "右上", "左侧", "居中", "右侧", "左下", "底部", "右下"]
    private static let ratios: [(String, CGFloat)] = [
        ("1∶1", 1), ("4∶3", 4/3), ("3∶2", 3/2), ("16∶9", 16/9),
        ("3∶4", 3/4), ("2∶3", 2/3), ("9∶16", 9/16)
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("背景").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button { choose(.none) } label: {
                    Text("无背景")
                        .foregroundStyle(background.style == .none ? KP.accent : Color.primary)
                        .padding(.horizontal, 10).frame(height: 24)
                        .background(background.style == .none ? KP.highlight : Color.primary.opacity(0.06), in: Capsule())
                        .contentShape(Capsule())
                }
                .accessibilityAddTraits(background.style == .none ? .isSelected : [])
                .help("移除背景和留白")
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.07), in: Circle())
                }
                .accessibilityLabel("收起背景面板").help("收起背景面板")
            }
            .buttonStyle(.plain).padding(.horizontal, 14).frame(height: 46)
            KPDivider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    gradients
                    colors
                    pictures
                    KPDivider()
                    adjustments.disabled(background.style == .none)
                }
                .disabled(pending != nil)
                .padding(.horizontal, 16).padding(.vertical, 14)
            }
        }
        .frame(width: 236)
        .font(.system(size: 12, weight: .medium))
        .background(KPGlass(radius: 17))
        .background {
            if background.style == .wallpaper {
                EditorWallpaperEvents { screen in
                    guard !importing, pending == nil, !wallpaper.loading else { return }
                    refreshWallpaper(on: screen, automatic: true)
                }.allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image]) { result in
            switch result {
            case .success(let url): pending = url
            case .failure: failed = true
            }
        }
        .task(id: pending) { if let pending { await load(pending) } }
        .alert("无法打开背景图片", isPresented: $failed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("已保留当前背景。请确认图片可在本机读取，或换一张图片。")
        }
        .onChange(of: source, initial: true) { _, source in
            if source.style == .image {
                customImage = background
                filePreview = source.thumbnail(side: 48)
            } else if source.style == .wallpaper {
                desktopPreview = source.hasImage ? source.thumbnail(side: 48) : nil
            }
        }
        .onDisappear {
            wallpaper.cancel()
            finishColorChange()
        }
    }

    private var gradients: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("渐变").foregroundStyle(KP.muted)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5), spacing: 8) {
                ForEach(ShotBackground.gradientNames.indices, id: \.self) { index in
                    swatch(.gradient(index), label: ShotBackground.gradientNames[index], radius: 9) {
                        if let image = Self.gradients[index] {
                            Image(decorative: image, scale: 2).resizable()
                        }
                    }
                }
            }
        }
    }

    private var colors: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("纯色").foregroundStyle(KP.muted)
                Spacer()
                ColorPicker("自定颜色", selection: color, supportsOpacity: false)
                    .labelsHidden().controlSize(.small).help("自定背景颜色")
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 8), spacing: 7) {
                ForEach(Self.colors.indices, id: \.self) { index in
                    let (title, rgb) = Self.colors[index]
                    swatch(.solid(rgb), label: title, radius: 20) { Self.color(rgb) }
                }
                swatch(.transparent, label: "透明背景，保留边距和阴影", radius: 20) {
                    Canvas { context, size in
                        let cell = size.width / 4
                        for i in 0..<16 where (i / 4 + i % 4).isMultiple(of: 2) {
                            let r = CGRect(x: CGFloat(i % 4) * cell, y: CGFloat(i / 4) * cell, width: cell, height: cell)
                            context.fill(Path(r), with: .color(.gray.opacity(0.6)))
                        }
                    }.background(.white)
                }
            }
        }
    }

    private func swatch<V: View>(_ style: ShotBackground.Style, label: String,
                                 radius: CGFloat, @ViewBuilder face: () -> V) -> some View {
        let chosen = background.style == style
        let shape = RoundedRectangle(cornerRadius: radius, style: .circular)
        return Button { choose(ShotBackground(style: style)) } label: {
            face().aspectRatio(1, contentMode: .fit).clipShape(shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.7))
                .overlay {
                    if chosen {
                        shape.inset(by: -2.4).stroke(KP.accent, lineWidth: 2)
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white).shadow(color: .black, radius: 1)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(label).accessibilityLabel(label)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private var pictures: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                sourceButton(.wallpaper, title: "桌面壁纸", icon: "desktopcomputer", preview: desktopPreview) {
                    refreshWallpaper(on: NSApp.keyWindow?.screen ?? NSScreen.main)
                }.help("读取当前屏幕的桌面壁纸，再次点击刷新")
                sourceButton(.image, title: customImage == nil ? "选取图片…" : "自选图", icon: "photo", preview: filePreview) {
                    wallpaper.cancel()
                    if let customImage {
                        if background.style != .image { choose(customImage) }
                    } else { importing = true }
                }
                if customImage != nil {
                    Button { wallpaper.cancel(); importing = true } label: {
                        Image(systemName: "plus").frame(width: 26, height: 30)
                            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
                    }.buttonStyle(.plain).help("更换图片…").accessibilityLabel("更换图片")
                }
            }
            if pending != nil || wallpaper.loading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
            if wallpaper.unavailable {
                Text("暂时无法读取桌面壁纸，当前背景未更改。点按「桌面壁纸」重试。")
                    .foregroundStyle(.secondary).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            if background.hasImage {
                adjustment("模糊", \.blur, limit: 60)
            }
        }
    }

    private func sourceButton(_ style: ShotBackground.Style, title: String, icon: String, preview: CGImage?,
                              action: @escaping () -> Void) -> some View {
        let chosen = background.style == style
        return Button(action: action) {
            HStack(spacing: 5) {
                if let preview {
                    Image(decorative: preview, scale: 2).resizable()
                        .frame(width: 18, height: 18).clipShape(RoundedRectangle(cornerRadius: 4))
                } else {
                    Image(systemName: icon)
                }
                Text(title)
            }
            .lineLimit(1).frame(maxWidth: .infinity).frame(height: 30)
            .foregroundStyle(chosen ? KP.accent : Color.primary)
            .background(chosen ? KP.highlight : Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private var adjustments: some View {
        VStack(spacing: 10) {
            adjustment("边距", \.padding, limit: 180)
            adjustment("阴影", \.shadow, limit: 60)
            adjustment("圆角", \.cornerRadius, limit: 50)
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("画布比例").foregroundStyle(KP.muted)
                    Picker("画布比例", selection: $background.ratio) {
                        Text("自动").tag(nil as CGFloat?)
                        ForEach(Self.ratios.indices, id: \.self) { i in
                            Text(Self.ratios[i].0).tag(Optional(Self.ratios[i].1))
                        }
                    }.labelsHidden().frame(width: 100, alignment: .leading)
                    Button {
                        finishColorChange()
                        background = source
                    } label: {
                        Label("还原参数", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(.link).disabled(background == source)
                    .help("保留当前背景，恢复默认边距、阴影、圆角、模糊和布局")
                }
                Spacer()
                VStack(alignment: .leading, spacing: 6) {
                    Text("对齐").foregroundStyle(KP.muted)
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(24), spacing: 2), count: 3), spacing: 2) {
                        ForEach(0..<9, id: \.self) { index in
                            let chosen = (background.ratio == nil ? 4 : background.alignment) == index
                            Button { background.alignment = index } label: {
                                RoundedRectangle(cornerRadius: 2.5)
                                    .fill(chosen ? KP.accent : Color.secondary.opacity(0.45))
                                    .frame(width: 9, height: 9)
                                    .offset(x: CGFloat(index % 3 - 1) * 3.5, y: CGFloat(index / 3 - 1) * 3.5)
                                    .frame(width: 18, height: 18)
                                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(chosen ? KP.accent : KP.line))
                                    .frame(width: 24, height: 24).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).accessibilityLabel(Self.alignments[index])
                            .accessibilityAddTraits(chosen ? .isSelected : [])
                        }
                    }
                    .frame(width: 76).disabled(background.ratio == nil)
                    .opacity(background.ratio == nil ? 0.5 : 1)
                    .help("选择固定画布比例后，可调整截图在画布中的位置")
                }
            }.padding(.top, 5)
        }
    }

    private func adjustment(_ title: String, _ key: WritableKeyPath<ShotBackground, CGFloat>,
                            limit: CGFloat) -> some View {
        let value = Binding(get: { background[keyPath: key] }, set: { background[keyPath: key] = $0.rounded() })
        return HStack(spacing: 8) {
            Text(title).foregroundStyle(KP.muted)
            Slider(value: value, in: 0...limit, onEditingChanged: { active in
                if active { finishColorChange() }
                onInteraction(active)
            }).controlSize(.small).accessibilityLabel(title)
            Text("\(Int(value.wrappedValue)) pt").monospacedDigit()
                .frame(width: 44, alignment: .trailing).lineLimit(1)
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
